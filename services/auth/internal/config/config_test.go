package config_test

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/services/auth/internal/config"
)

var authEnvKeys = []string{
	"AUTH_MODE",
	"AUTH_ADDR",
	"AUTH_DATA_DIR",
	"AUTH_DB_PATH",
	"AUTH_TLS_CERT_FILE",
	"AUTH_TLS_KEY_FILE",
	"AUTH_SHUTDOWN_TIMEOUT",
	"AUTH_JOIN_CODE",
	"AUTH_RELEASE_DIR",
}

func clearAuthEnv(t *testing.T) {
	t.Helper()
	for _, key := range authEnvKeys {
		t.Setenv(key, "")
	}
}

func writeTLSFiles(t *testing.T) (certFile, keyFile string) {
	t.Helper()

	dir := t.TempDir()
	certFile = filepath.Join(dir, "cert.pem")
	keyFile = filepath.Join(dir, "key.pem")
	if err := os.WriteFile(certFile, []byte("test-certificate"), 0o600); err != nil {
		t.Fatalf("write cert: %v", err)
	}
	if err := os.WriteFile(keyFile, []byte("test-key"), 0o600); err != nil {
		t.Fatalf("write key: %v", err)
	}
	return certFile, keyFile
}

func TestOnlineAndOfflineSelectIsolatedDatabasePaths(t *testing.T) {
	clearAuthEnv(t)
	dataDir := t.TempDir()
	t.Setenv("AUTH_DATA_DIR", dataDir)

	offline, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("offline Load() error = %v", err)
	}
	if offline.Mode != config.ModeOffline {
		t.Fatalf("default mode = %q, want %q", offline.Mode, config.ModeOffline)
	}
	wantOfflinePath := filepath.Join(dataDir, "offline", "auth.db")
	if offline.DatabasePath != wantOfflinePath {
		t.Fatalf("offline database path = %q, want %q", offline.DatabasePath, wantOfflinePath)
	}
	if offline.TLSEnabled() {
		t.Fatal("offline config unexpectedly enables TLS by default")
	}

	t.Setenv("AUTH_MODE", "online")
	t.Setenv("AUTH_JOIN_CODE", "test-join-code")

	online, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("online Load() error = %v", err)
	}
	if online.Mode != config.ModeOnline {
		t.Fatalf("online mode = %q, want %q", online.Mode, config.ModeOnline)
	}
	wantOnlinePath := filepath.Join(dataDir, "online", "auth.db")
	if online.DatabasePath != wantOnlinePath {
		t.Fatalf("online database path = %q, want %q", online.DatabasePath, wantOnlinePath)
	}
	if online.DatabasePath == offline.DatabasePath {
		t.Fatal("online and offline default database paths must be isolated")
	}
	if online.Address == offline.Address {
		t.Fatal("online and offline default addresses should not collide")
	}
}

func TestOnlineAllowsLoopbackBehindCaddy(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "online")
	t.Setenv("AUTH_JOIN_CODE", "test-join-code")

	cfg, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("online loopback config error = %v", err)
	}
	if cfg.TLSEnabled() {
		t.Fatal("online mode should leave TLS termination to Caddy by default")
	}

	t.Setenv("AUTH_ADDR", "0.0.0.0:8081")
	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("online public plaintext address was accepted")
	}
}

func TestTLSFilesMustBeConfiguredTogether(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "online")
	t.Setenv("AUTH_JOIN_CODE", "test-join-code")

	certFile, keyFile := writeTLSFiles(t)
	t.Setenv("AUTH_TLS_CERT_FILE", certFile)
	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("online mode with only a certificate was accepted")
	}

	t.Setenv("AUTH_TLS_KEY_FILE", keyFile)
	if _, err := config.Load(config.Overrides{}); err != nil {
		t.Fatalf("online mode with TLS files error = %v", err)
	}
}

func TestOnlineRejectsMissingTLSFile(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "online")
	t.Setenv("AUTH_JOIN_CODE", "test-join-code")
	t.Setenv("AUTH_TLS_CERT_FILE", filepath.Join(t.TempDir(), "missing-cert.pem"))
	t.Setenv("AUTH_TLS_KEY_FILE", filepath.Join(t.TempDir(), "missing-key.pem"))

	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("online mode with missing TLS files was accepted")
	}
}

func TestListenersMustBeLoopback(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "offline")

	t.Setenv("AUTH_ADDR", "0.0.0.0:8091")
	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("plaintext public listen address was accepted")
	}

	t.Setenv("AUTH_ADDR", "[::1]:8091")
	if _, err := config.Load(config.Overrides{}); err != nil {
		t.Fatalf("IPv6 loopback address error = %v", err)
	}

	certFile, keyFile := writeTLSFiles(t)
	t.Setenv("AUTH_ADDR", "0.0.0.0:8091")
	t.Setenv("AUTH_TLS_CERT_FILE", certFile)
	t.Setenv("AUTH_TLS_KEY_FILE", keyFile)
	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("public TLS address was accepted; Caddy must be the public entry point")
	}
}

func TestOverridesWinOverEnvironment(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "offline")
	t.Setenv("AUTH_ADDR", "127.0.0.1:1111")
	t.Setenv("AUTH_DB_PATH", "environment.db")

	cfg, err := config.Load(config.Overrides{
		Mode:         "offline",
		Address:      "127.0.0.1:2222",
		DatabasePath: "override.db",
	})
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.Address != "127.0.0.1:2222" {
		t.Fatalf("address = %q", cfg.Address)
	}
	if cfg.DatabasePath != "override.db" {
		t.Fatalf("database path = %q", cfg.DatabasePath)
	}
}

func TestInvalidModeIsRejected(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "staging")

	_, err := config.Load(config.Overrides{})
	if err == nil {
		t.Fatal("invalid mode was accepted")
	}
	if !strings.Contains(err.Error(), "invalid") {
		t.Fatalf("error = %v, want an invalid-mode message", err)
	}
}

func TestInvalidShutdownTimeoutIsRejected(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_SHUTDOWN_TIMEOUT", "not-a-duration")

	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("invalid shutdown timeout was accepted")
	}
}

func TestOnlineRequiresAPrivateJoinCode(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "online")

	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("online mode without AUTH_JOIN_CODE was accepted")
	}

	t.Setenv("AUTH_JOIN_CODE", "correct-horse-join")
	cfg, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("online mode with AUTH_JOIN_CODE error = %v", err)
	}
	if !cfg.RequireJoinCode() {
		t.Fatal("online config does not require the join code")
	}
	if cfg.JoinCode != "correct-horse-join" {
		t.Fatalf("join code = %q", cfg.JoinCode)
	}
}

func TestDatabaseOnlyAllowsMigrationWithoutJoinCodeOrTLS(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "online")
	t.Setenv("AUTH_DB_PATH", filepath.Join(t.TempDir(), "auth.db"))

	if _, err := config.Load(config.Overrides{}); err == nil {
		t.Fatal("online mode without a join code was accepted for a full service")
	}
	cfg, err := config.Load(config.Overrides{DatabaseOnly: true})
	if err != nil {
		t.Fatalf("database-only config error = %v", err)
	}
	if cfg.Mode != config.ModeOnline {
		t.Fatalf("mode = %q", cfg.Mode)
	}
	if !strings.HasSuffix(cfg.DatabasePath, "auth.db") {
		t.Fatalf("database path = %q", cfg.DatabasePath)
	}
}

func TestOfflineMayOmitOrRequireTheJoinCode(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "offline")

	cfg, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("offline mode without a join code error = %v", err)
	}
	if cfg.RequireJoinCode() {
		t.Fatal("offline config requires a join code by default")
	}

	t.Setenv("AUTH_JOIN_CODE", "local-private-code")
	cfg, err = config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("offline mode with a join code error = %v", err)
	}
	if !cfg.RequireJoinCode() {
		t.Fatal("offline config with a join code does not require it")
	}
}

func TestJoinCodeLengthIsValidatedWithoutEchoingIt(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "online")

	for _, code := range []string{"short", strings.Repeat("a", 257)} {
		t.Setenv("AUTH_JOIN_CODE", code)
		_, err := config.Load(config.Overrides{})
		if err == nil {
			t.Fatalf("join code of length %d was accepted", len(code))
		}
		if strings.Contains(err.Error(), code) {
			t.Fatalf("error leaks the join code: %v", err)
		}
	}
}

func TestJoinCodeOverrideWinsOverEnvironment(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_MODE", "offline")
	t.Setenv("AUTH_JOIN_CODE", "environment-code")

	cfg, err := config.Load(config.Overrides{JoinCode: "override-code"})
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.JoinCode != "override-code" {
		t.Fatalf("join code = %q, want override-code", cfg.JoinCode)
	}
}

func TestDefaultDatabasePathHelper(t *testing.T) {
	if got, want := config.DefaultDatabasePath(config.ModeOnline, "/srv/auth"), filepath.Join("/srv/auth", "online", "auth.db"); got != want {
		t.Fatalf("online path = %q, want %q", got, want)
	}
	if got, want := config.DefaultDatabasePath(config.ModeOffline, "/srv/auth"), filepath.Join("/srv/auth", "offline", "auth.db"); got != want {
		t.Fatalf("offline path = %q, want %q", got, want)
	}
}

func TestReleaseDirectoryIsOptionalAndMustExist(t *testing.T) {
	clearAuthEnv(t)

	cfg, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("Load() without release dir error = %v", err)
	}
	if cfg.ReleaseDir != "" {
		t.Fatalf("release dir = %q, want empty", cfg.ReleaseDir)
	}

	dir := t.TempDir()
	t.Setenv("AUTH_RELEASE_DIR", dir)
	cfg, err = config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("Load() with release dir error = %v", err)
	}
	if cfg.ReleaseDir != dir {
		t.Fatalf("release dir = %q, want %q", cfg.ReleaseDir, dir)
	}

	missing := filepath.Join(dir, "missing")
	if _, err := config.Load(config.Overrides{ReleaseDir: missing}); err == nil {
		t.Fatal("missing release directory was accepted")
	}

	file := filepath.Join(dir, "file")
	if err := os.WriteFile(file, []byte("x"), 0o600); err != nil {
		t.Fatalf("write file: %v", err)
	}
	if _, err := config.Load(config.Overrides{ReleaseDir: file}); err == nil {
		t.Fatal("release directory pointing at a file was accepted")
	}
}

func TestPublicURLIsNormalizedAndValidated(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_PUBLIC_URL", " https://portal.example.test/ ")

	cfg, err := config.Load(config.Overrides{})
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if want := "https://portal.example.test"; cfg.PublicURL != want {
		t.Fatalf("PublicURL = %q, want %q", cfg.PublicURL, want)
	}

	for _, value := range []string{
		"portal.example.test",
		"ftp://portal.example.test",
		"https://portal.example.test/base",
		"https://portal.example.test/?x=1",
	} {
		value := value
		t.Run(value, func(t *testing.T) {
			clearAuthEnv(t)
			t.Setenv("AUTH_PUBLIC_URL", value)
			if _, err := config.Load(config.Overrides{}); err == nil {
				t.Fatalf("Load() error = nil for %q, want validation error", value)
			}
		})
	}
}

func TestPublicURLOverrideWinsOverEnvironment(t *testing.T) {
	clearAuthEnv(t)
	t.Setenv("AUTH_PUBLIC_URL", "https://env.example.test")

	cfg, err := config.Load(config.Overrides{PublicURL: "http://127.0.0.1:8091"})
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if want := "http://127.0.0.1:8091"; cfg.PublicURL != want {
		t.Fatalf("PublicURL = %q, want %q", cfg.PublicURL, want)
	}
}

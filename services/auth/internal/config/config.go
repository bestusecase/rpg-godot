// Package config loads and validates auth/portal service configuration.
//
// Online and offline modes deliberately resolve to different default database
// paths. The two worlds must never share accounts, characters, or the dead
// archive, even when both services run on the same machine.
package config

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Mode selects the deployment profile.
type Mode string

const (
	// ModeOnline is the public VPS profile. It listens on loopback behind Caddy,
	// which terminates public TLS. Direct TLS is supported when a certificate
	// pair is configured; non-loopback plaintext is always rejected.
	ModeOnline Mode = "online"
	// ModeOffline is the local single-player profile. It listens on loopback and
	// may use plaintext HTTP because traffic never leaves the machine.
	ModeOffline Mode = "offline"
)

const (
	defaultMode            = ModeOffline
	defaultDataDir         = "data"
	defaultOnlineAddr      = "127.0.0.1:8081"
	defaultOfflineAddr     = "127.0.0.1:8091"
	defaultShutdownTimeout = 10 * time.Second

	envMode            = "AUTH_MODE"
	envAddr            = "AUTH_ADDR"
	envDataDir         = "AUTH_DATA_DIR"
	envDBPath          = "AUTH_DB_PATH"
	envTLSCertFile     = "AUTH_TLS_CERT_FILE"
	envTLSKeyFile      = "AUTH_TLS_KEY_FILE"
	envShutdownTimeout = "AUTH_SHUTDOWN_TIMEOUT"
	envJoinCode        = "AUTH_JOIN_CODE"
	envReleaseDir      = "AUTH_RELEASE_DIR"
	envPublicURL       = "AUTH_PUBLIC_URL"

	minJoinCodeLength = 8
	maxJoinCodeLength = 256
)

// Config is the validated runtime configuration.
type Config struct {
	Mode            Mode
	Address         string
	DatabasePath    string
	TLSCertFile     string
	TLSKeyFile      string
	ShutdownTimeout time.Duration
	JoinCode        string
	ReleaseDir      string
	// PublicURL is the externally reachable portal base URL, for example
	// https://portal.example.test. When set, verification emails include a
	// clickable link under it. Empty keeps the code-only message.
	PublicURL string
}

// Overrides lets command-line flags win over environment variables. Empty
// values fall through to the environment and then to defaults.
type Overrides struct {
	Mode         string
	Address      string
	DatabasePath string
	TLSCertFile  string
	TLSKeyFile   string
	JoinCode     string
	ReleaseDir   string
	PublicURL    string
	// DatabaseOnly resolves the database settings for a migration-only run.
	// The process opens no listener, so the online join code and TLS files are
	// not required; the code-deploy orchestrator uses this to migrate a
	// stopped deployment before starting the new build.
	DatabaseOnly bool
}

// TLSEnabled reports whether the service should serve HTTPS.
func (c Config) TLSEnabled() bool {
	return c.TLSCertFile != "" && c.TLSKeyFile != ""
}

// RequireJoinCode reports whether registration must present the private join
// code. Online mode always requires it. Offline mode requires it only when the
// operator deliberately configured one.
func (c Config) RequireJoinCode() bool {
	return c.Mode == ModeOnline || c.JoinCode != ""
}

// Load resolves environment variables and flag overrides, validates them, and
// returns a Config. It is safe to call before opening any database.
func Load(overrides Overrides) (Config, error) {
	mode := Mode(firstNonEmpty(overrides.Mode, os.Getenv(envMode), string(defaultMode)))

	switch mode {
	case ModeOnline, ModeOffline:
	default:
		return Config{}, fmt.Errorf("invalid %s %q: want %q or %q", envMode, mode, ModeOnline, ModeOffline)
	}

	address := firstNonEmpty(overrides.Address, os.Getenv(envAddr), defaultAddress(mode))
	databasePath := firstNonEmpty(overrides.DatabasePath, os.Getenv(envDBPath), defaultDatabasePath(mode))
	certFile := firstNonEmpty(overrides.TLSCertFile, os.Getenv(envTLSCertFile))
	keyFile := firstNonEmpty(overrides.TLSKeyFile, os.Getenv(envTLSKeyFile))
	joinCode := firstNonEmpty(overrides.JoinCode, os.Getenv(envJoinCode))
	releaseDir := firstNonEmpty(overrides.ReleaseDir, os.Getenv(envReleaseDir))
	if releaseDir != "" {
		releaseDir = filepath.Clean(releaseDir)
	}
	publicURL := strings.TrimRight(
		strings.TrimSpace(firstNonEmpty(overrides.PublicURL, os.Getenv(envPublicURL))),
		"/",
	)

	shutdownTimeout, err := shutdownTimeout()
	if err != nil {
		return Config{}, err
	}

	cfg := Config{
		Mode:            mode,
		Address:         address,
		DatabasePath:    filepath.Clean(databasePath),
		TLSCertFile:     certFile,
		TLSKeyFile:      keyFile,
		ShutdownTimeout: shutdownTimeout,
		JoinCode:        joinCode,
		ReleaseDir:      releaseDir,
		PublicURL:       publicURL,
	}

	if err := validate(cfg, overrides.DatabaseOnly); err != nil {
		return Config{}, err
	}

	return cfg, nil
}

// DefaultDatabasePath returns the database path for mode when AUTH_DB_PATH is
// unset. It is exported so documentation and tests can share the rule.
func DefaultDatabasePath(mode Mode, dataDir string) string {
	if dataDir == "" {
		dataDir = defaultDataDir
	}
	return filepath.Join(dataDir, string(mode), "auth.db")
}

func defaultAddress(mode Mode) string {
	if mode == ModeOnline {
		return defaultOnlineAddr
	}
	return defaultOfflineAddr
}

func defaultDatabasePath(mode Mode) string {
	return DefaultDatabasePath(mode, os.Getenv(envDataDir))
}

func shutdownTimeout() (time.Duration, error) {
	raw := strings.TrimSpace(os.Getenv(envShutdownTimeout))
	if raw == "" {
		return defaultShutdownTimeout, nil
	}

	d, err := time.ParseDuration(raw)
	if err != nil {
		return 0, fmt.Errorf("invalid %s %q: %w", envShutdownTimeout, raw, err)
	}
	if d <= 0 {
		return 0, fmt.Errorf("invalid %s %q: must be positive", envShutdownTimeout, raw)
	}
	return d, nil
}

func validate(cfg Config, databaseOnly bool) error {
	if cfg.Address == "" {
		return errors.New("auth address must not be empty")
	}

	host, _, err := net.SplitHostPort(cfg.Address)
	if err != nil {
		return fmt.Errorf("invalid auth address %q: %w", cfg.Address, err)
	}

	if cfg.DatabasePath == "" || cfg.DatabasePath == "." {
		return errors.New("database path must not be empty")
	}

	if (cfg.TLSCertFile == "") != (cfg.TLSKeyFile == "") {
		return errors.New("TLS certificate and key must be configured together")
	}

	// A migration-only run opens the database and nothing else, so it does not
	// need the listener's TLS pair or the online registration secret.
	if !databaseOnly {
		if cfg.TLSEnabled() {
			if err := requireRegularFile(envTLSCertFile, cfg.TLSCertFile); err != nil {
				return err
			}
			if err := requireRegularFile(envTLSKeyFile, cfg.TLSKeyFile); err != nil {
				return err
			}
		}

		if cfg.Mode == ModeOnline && cfg.JoinCode == "" {
			return fmt.Errorf("%s is required in online mode", envJoinCode)
		}
	}
	if cfg.JoinCode != "" {
		// Never include the value in an error: the join code is a shared secret.
		if len(cfg.JoinCode) < minJoinCodeLength {
			return fmt.Errorf("%s must be at least %d characters", envJoinCode, minJoinCodeLength)
		}
		if len(cfg.JoinCode) > maxJoinCodeLength {
			return fmt.Errorf("%s must be at most %d characters", envJoinCode, maxJoinCodeLength)
		}
	}

	if cfg.PublicURL != "" {
		parsed, err := url.Parse(cfg.PublicURL)
		if err != nil || parsed.Host == "" {
			return fmt.Errorf("%s must be an absolute http(s) URL", envPublicURL)
		}
		if parsed.Scheme != "https" && parsed.Scheme != "http" {
			return fmt.Errorf("%s must use http or https", envPublicURL)
		}
		if parsed.RawQuery != "" || parsed.Fragment != "" || parsed.Path != "" {
			return fmt.Errorf("%s must be a base URL with no path, query, or fragment", envPublicURL)
		}
	}

	// Public TLS is Caddy's job. Every backend listener stays on loopback so a
	// misconfiguration cannot expose the service directly.
	if !isLoopback(host) {
		return fmt.Errorf("auth address %q must be loopback; Caddy is the public entry point", cfg.Address)
	}

	if cfg.ReleaseDir != "" {
		info, err := os.Stat(cfg.ReleaseDir)
		if err != nil {
			return fmt.Errorf("%s %q: %w", envReleaseDir, cfg.ReleaseDir, err)
		}
		if !info.IsDir() {
			return fmt.Errorf("%s %q is not a directory", envReleaseDir, cfg.ReleaseDir)
		}
	}

	return nil
}

func requireRegularFile(name, path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("%s %q: %w", name, path, err)
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("%s %q is not a regular file", name, path)
	}
	return nil
}

func isLoopback(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if trimmed := strings.TrimSpace(value); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

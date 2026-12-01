// Package config resolves data-deploy worker settings from flags, environment,
// and defaults.
package config

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	defaultDataDir         = "data/data-deploy"
	defaultMainBranch      = "main"
	defaultStagePrefixes   = "feat/"
	defaultPollInterval    = 30 * time.Second
	defaultGodotBinary     = "godot"
	defaultValidateTimeout = 2 * time.Minute
	defaultManifestPath    = "content/manifest.json"

	envRepoURL         = "DATA_DEPLOY_REPO"
	envDataDir         = "DATA_DEPLOY_DATA_DIR"
	envMainBranch      = "DATA_DEPLOY_MAIN_BRANCH"
	envStagePrefixes   = "DATA_DEPLOY_STAGE_PREFIXES"
	envPollInterval    = "DATA_DEPLOY_POLL_INTERVAL"
	envGodotBinary     = "DATA_DEPLOY_GODOT"
	envValidateTimeout = "DATA_DEPLOY_VALIDATE_TIMEOUT"
	envManifestPath    = "DATA_DEPLOY_MANIFEST"
)

// Config is the validated worker configuration.
type Config struct {
	RepoURL         string
	DataDir         string
	MainBranch      string
	StagePrefixes   []string
	PollInterval    time.Duration
	GodotBinary     string
	ValidateTimeout time.Duration
	ManifestPath    string
}

// Overrides lets command-line flags win over environment variables. Empty
// values fall through to the environment and then to defaults.
type Overrides struct {
	RepoURL         string
	DataDir         string
	MainBranch      string
	StagePrefixes   string
	PollInterval    string
	GodotBinary     string
	ValidateTimeout string
	ManifestPath    string
}

// Load resolves and validates the configuration. RepoURL is optional here so
// status and rollback work offline; run and poll call RequireRepo.
func Load(overrides Overrides) (Config, error) {
	pollInterval, err := durationValue(firstNonEmpty(overrides.PollInterval, os.Getenv(envPollInterval)), defaultPollInterval, envPollInterval)
	if err != nil {
		return Config{}, err
	}
	validateTimeout, err := durationValue(
		firstNonEmpty(overrides.ValidateTimeout, os.Getenv(envValidateTimeout)),
		defaultValidateTimeout,
		envValidateTimeout,
	)
	if err != nil {
		return Config{}, err
	}

	manifestPath := firstNonEmpty(overrides.ManifestPath, os.Getenv(envManifestPath), defaultManifestPath)
	manifestPath = filepath.ToSlash(filepath.Clean(manifestPath))

	cfg := Config{
		RepoURL:         strings.TrimSpace(firstNonEmpty(overrides.RepoURL, os.Getenv(envRepoURL))),
		DataDir:         firstNonEmpty(overrides.DataDir, os.Getenv(envDataDir), defaultDataDir),
		MainBranch:      strings.TrimSpace(firstNonEmpty(overrides.MainBranch, os.Getenv(envMainBranch), defaultMainBranch)),
		StagePrefixes:   parsePrefixes(firstNonEmpty(overrides.StagePrefixes, os.Getenv(envStagePrefixes), defaultStagePrefixes)),
		PollInterval:    pollInterval,
		GodotBinary:     strings.TrimSpace(firstNonEmpty(overrides.GodotBinary, os.Getenv(envGodotBinary), defaultGodotBinary)),
		ValidateTimeout: validateTimeout,
		ManifestPath:    manifestPath,
	}
	if err := validate(cfg); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

// RequireRepo fails when no source repository was configured.
func (c Config) RequireRepo() error {
	if c.RepoURL == "" {
		return fmt.Errorf("source repository is required (set --repo or %s)", envRepoURL)
	}
	return nil
}

func validate(cfg Config) error {
	if cfg.DataDir == "" {
		return errors.New("data directory is empty")
	}
	if cfg.MainBranch == "" {
		return errors.New("main branch is empty")
	}
	if len(cfg.StagePrefixes) == 0 {
		return errors.New("at least one feature-branch prefix is required")
	}
	for _, prefix := range cfg.StagePrefixes {
		if prefix == "" {
			return errors.New("feature-branch prefix is empty")
		}
		if strings.HasPrefix(prefix, "refs/") {
			return fmt.Errorf("feature-branch prefix %q must not start with refs/", prefix)
		}
	}
	if cfg.PollInterval <= 0 {
		return errors.New("poll interval must be positive")
	}
	if cfg.GodotBinary == "" {
		return errors.New("Godot binary is empty")
	}
	if cfg.ValidateTimeout <= 0 {
		return errors.New("validation timeout must be positive")
	}
	if cfg.ManifestPath == "" || cfg.ManifestPath == "." {
		return errors.New("manifest path is empty")
	}
	if filepath.IsAbs(cfg.ManifestPath) || strings.HasPrefix(cfg.ManifestPath, "../") || cfg.ManifestPath == ".." {
		return fmt.Errorf("manifest path %q must stay inside the repository", cfg.ManifestPath)
	}
	return nil
}

func durationValue(raw string, fallback time.Duration, name string) (time.Duration, error) {
	if raw == "" {
		return fallback, nil
	}
	parsed, err := time.ParseDuration(raw)
	if err != nil {
		return 0, fmt.Errorf("invalid %s %q: %w", name, raw, err)
	}
	if parsed <= 0 {
		return 0, fmt.Errorf("invalid %s %q: must be positive", name, raw)
	}
	return parsed, nil
}

func parsePrefixes(raw string) []string {
	prefixes := make([]string, 0)
	for _, part := range strings.Split(raw, ",") {
		part = strings.TrimSpace(part)
		if part != "" {
			prefixes = append(prefixes, part)
		}
	}
	return prefixes
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}

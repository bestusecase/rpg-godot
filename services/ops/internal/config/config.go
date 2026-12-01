// Package config resolves ops CLI settings from a JSON file, environment
// variables, flags, and defaults.
//
// The ops CLI is an operator tool. It reads the auth health endpoint and the
// game server's loopback admin socket, reads the auth database, and reads the
// data-deploy state document. It never writes any of those surfaces except
// through the documented service-control commands (local process signals and
// the data-deploy rollback command).
package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	// CurrentSchemaVersion is the config document shape understood here.
	CurrentSchemaVersion = 1

	defaultAuthURL            = "http://127.0.0.1:8081"
	defaultGameAdmin          = "127.0.0.1:9101"
	defaultDeployBinary       = "data-deploy"
	defaultAuthTimeout        = 3 * time.Second
	defaultGameTimeout        = 3 * time.Second
	defaultDatabaseTimeout    = 3 * time.Second
	defaultWorkerStaleAfter   = 2 * time.Minute
	defaultAutosaveStaleAfter = 45 * time.Second
	defaultStopTimeout        = 10 * time.Second
)

// Environment variable names. They sit beside the service-specific variables
// already documented by auth (AUTH_*) and data-deploy (DATA_DEPLOY_*).
const (
	EnvConfig             = "RPG_OPS_CONFIG"
	EnvAuthURL            = "RPG_OPS_AUTH_URL"
	EnvGameAdmin          = "RPG_OPS_GAME_ADMIN"
	EnvDatabasePath       = "RPG_OPS_DB_PATH"
	EnvDeployDataDir      = "RPG_OPS_DEPLOY_DATA_DIR"
	EnvDeployBinary       = "RPG_OPS_DEPLOY_BINARY"
	EnvWorkerStaleAfter   = "RPG_OPS_WORKER_STALE_AFTER"
	EnvAutosaveStaleAfter = "RPG_OPS_AUTOSAVE_STALE_AFTER"
)

// Status is the read-only surface the status command probes.
type Status struct {
	AuthURL            string `json:"auth_url"`
	GameAdmin          string `json:"game_admin"`
	DatabasePath       string `json:"database_path"`
	DeployDataDir      string `json:"deploy_data_dir"`
	DeployBinary       string `json:"deploy_binary"`
	AuthTimeout        string `json:"auth_timeout"`
	GameTimeout        string `json:"game_timeout"`
	DatabaseTimeout    string `json:"database_timeout"`
	WorkerStaleAfter   string `json:"worker_stale_after"`
	AutosaveStaleAfter string `json:"autosave_stale_after"`
}

// Service describes one locally supervised process. Control is deliberately
// local: the ops CLI starts a child, records its PID, and signals it. No game
// RPC or auth endpoint can start, stop, or restart a service.
type Service struct {
	Command     []string          `json:"command"`
	Workdir     string            `json:"workdir"`
	Env         map[string]string `json:"env"`
	PIDFile     string            `json:"pid_file"`
	LogFile     string            `json:"log_file"`
	StopTimeout string            `json:"stop_timeout"`
}

// Config is the resolved ops configuration.
type Config struct {
	SchemaVersion int                `json:"schema_version"`
	Status        Status             `json:"status"`
	Services      map[string]Service `json:"services"`

	// baseDir is the directory containing the config file. Relative paths in
	// the document resolve against it so one file can be moved with its data.
	baseDir string
}

// Overrides lets command-line flags win over the config file and environment.
// Empty values fall through.
type Overrides struct {
	Status Status
}

// Load resolves configuration. A config path may be empty, which is normal for
// the status command: defaults and flag overrides are enough for a read-only
// probe on the documented loopback ports.
func Load(path string, overrides Overrides) (Config, error) {
	cfg := Config{
		SchemaVersion: CurrentSchemaVersion,
		Status: Status{
			AuthURL:            defaultAuthURL,
			GameAdmin:          defaultGameAdmin,
			DatabasePath:       "",
			DeployDataDir:      "",
			DeployBinary:       defaultDeployBinary,
			AuthTimeout:        defaultAuthTimeout.String(),
			GameTimeout:        defaultGameTimeout.String(),
			DatabaseTimeout:    defaultDatabaseTimeout.String(),
			WorkerStaleAfter:   defaultWorkerStaleAfter.String(),
			AutosaveStaleAfter: defaultAutosaveStaleAfter.String(),
		},
		Services: map[string]Service{},
	}

	if strings.TrimSpace(path) == "" {
		path = strings.TrimSpace(os.Getenv(EnvConfig))
	}
	if path != "" {
		absolute, err := filepath.Abs(path)
		if err != nil {
			return Config{}, fmt.Errorf("resolve config path: %w", err)
		}
		raw, err := os.ReadFile(absolute)
		if err != nil {
			return Config{}, fmt.Errorf("read config %q: %w", absolute, err)
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			return Config{}, fmt.Errorf("parse config %q: %w", absolute, err)
		}
		cfg.baseDir = filepath.Dir(absolute)
	}

	cfg.applyEnvironment()
	applyStatusOverrides(&cfg.Status, overrides.Status)
	cfg.normalizePaths()
	if err := cfg.validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

func (c *Config) applyEnvironment() {
	applyEnv(&c.Status.AuthURL, EnvAuthURL)
	applyEnv(&c.Status.GameAdmin, EnvGameAdmin)
	applyEnv(&c.Status.DatabasePath, EnvDatabasePath)
	applyEnv(&c.Status.DeployDataDir, EnvDeployDataDir)
	applyEnv(&c.Status.DeployBinary, EnvDeployBinary)
	applyEnv(&c.Status.WorkerStaleAfter, EnvWorkerStaleAfter)
	applyEnv(&c.Status.AutosaveStaleAfter, EnvAutosaveStaleAfter)
}

func applyEnv(target *string, name string) {
	if value := strings.TrimSpace(os.Getenv(name)); value != "" {
		*target = value
	}
}

func applyStatusOverrides(status *Status, overrides Status) {
	setIfNotEmpty(&status.AuthURL, overrides.AuthURL)
	setIfNotEmpty(&status.GameAdmin, overrides.GameAdmin)
	setIfNotEmpty(&status.DatabasePath, overrides.DatabasePath)
	setIfNotEmpty(&status.DeployDataDir, overrides.DeployDataDir)
	setIfNotEmpty(&status.DeployBinary, overrides.DeployBinary)
	setIfNotEmpty(&status.AuthTimeout, overrides.AuthTimeout)
	setIfNotEmpty(&status.GameTimeout, overrides.GameTimeout)
	setIfNotEmpty(&status.DatabaseTimeout, overrides.DatabaseTimeout)
	setIfNotEmpty(&status.WorkerStaleAfter, overrides.WorkerStaleAfter)
	setIfNotEmpty(&status.AutosaveStaleAfter, overrides.AutosaveStaleAfter)
}

func setIfNotEmpty(target *string, value string) {
	if strings.TrimSpace(value) != "" {
		*target = value
	}
}

// normalizePaths resolves relative file paths against the config directory.
// URLs and host:port addresses are left untouched.
func (c *Config) normalizePaths() {
	c.Status.DatabasePath = c.resolvePath(c.Status.DatabasePath)
	c.Status.DeployDataDir = c.resolvePath(c.Status.DeployDataDir)
	for name, service := range c.Services {
		service.Workdir = c.resolvePath(service.Workdir)
		service.PIDFile = c.resolvePath(service.PIDFile)
		service.LogFile = c.resolvePath(service.LogFile)
		c.Services[name] = service
	}
}

func (c *Config) resolvePath(path string) string {
	path = strings.TrimSpace(path)
	if path == "" || filepath.IsAbs(path) {
		return path
	}
	if c.baseDir == "" {
		absolute, err := filepath.Abs(path)
		if err != nil {
			return path
		}
		return absolute
	}
	return filepath.Join(c.baseDir, path)
}

func (c *Config) validate() error {
	if c.SchemaVersion == 0 {
		c.SchemaVersion = CurrentSchemaVersion
	}
	if c.SchemaVersion != CurrentSchemaVersion {
		return fmt.Errorf(
			"unsupported config schema_version %d (want %d)",
			c.SchemaVersion, CurrentSchemaVersion,
		)
	}

	durations := map[string]string{
		"auth_timeout":         c.Status.AuthTimeout,
		"game_timeout":         c.Status.GameTimeout,
		"database_timeout":     c.Status.DatabaseTimeout,
		"worker_stale_after":   c.Status.WorkerStaleAfter,
		"autosave_stale_after": c.Status.AutosaveStaleAfter,
	}
	for name, value := range durations {
		parsed, err := time.ParseDuration(value)
		if err != nil || parsed <= 0 {
			return fmt.Errorf("%s must be a positive duration, got %q", name, value)
		}
	}

	if strings.TrimSpace(c.Status.AuthURL) != "" && !isHTTPURL(c.Status.AuthURL) {
		return fmt.Errorf("auth_url %q must be an http:// or https:// URL", c.Status.AuthURL)
	}
	for name, service := range c.Services {
		if strings.TrimSpace(name) == "" {
			return errors.New("service name must not be empty")
		}
		if len(service.Command) == 0 || strings.TrimSpace(service.Command[0]) == "" {
			return fmt.Errorf("service %q has no command", name)
		}
		if strings.TrimSpace(service.PIDFile) == "" {
			return fmt.Errorf("service %q has no pid_file", name)
		}
		if service.StopTimeout != "" {
			parsed, err := time.ParseDuration(service.StopTimeout)
			if err != nil || parsed <= 0 {
				return fmt.Errorf("service %q has an invalid stop_timeout %q", name, service.StopTimeout)
			}
		}
	}
	return nil
}

func isHTTPURL(raw string) bool {
	lower := strings.ToLower(strings.TrimSpace(raw))
	return strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://")
}

// Duration parses a configured duration, falling back when it is empty or
// invalid. Validation keeps invalid values out, so the fallback is defensive.
func Duration(raw string, fallback time.Duration) time.Duration {
	parsed, err := time.ParseDuration(strings.TrimSpace(raw))
	if err != nil || parsed <= 0 {
		return fallback
	}
	return parsed
}

// ShutdownGrace returns the configured per-service shutdown grace.
func (s Service) ShutdownGrace() time.Duration {
	return Duration(s.StopTimeout, defaultStopTimeout)
}

// AuthProbeTimeout returns the auth probe timeout.
func (s Status) AuthProbeTimeout() time.Duration {
	return Duration(s.AuthTimeout, defaultAuthTimeout)
}

// GameProbeTimeout returns the game admin probe timeout.
func (s Status) GameProbeTimeout() time.Duration {
	return Duration(s.GameTimeout, defaultGameTimeout)
}

// DatabaseProbeTimeout returns the database probe timeout.
func (s Status) DatabaseProbeTimeout() time.Duration {
	return Duration(s.DatabaseTimeout, defaultDatabaseTimeout)
}

// WorkerStaleBudget returns the data-deploy poll freshness budget.
func (s Status) WorkerStaleBudget() time.Duration {
	return Duration(s.WorkerStaleAfter, defaultWorkerStaleAfter)
}

// AutosaveStaleBudget returns the autosave freshness budget.
func (s Status) AutosaveStaleBudget() time.Duration {
	return Duration(s.AutosaveStaleAfter, defaultAutosaveStaleAfter)
}

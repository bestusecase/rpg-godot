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

	defaultServerBinary  = "/usr/local/bin/rpg-godot-server"
	defaultAuthBinary    = "/usr/local/bin/portal"
	defaultSnapshotDir   = "/var/lib/rpg-godot/snapshots"
	defaultBuildBackup   = "/var/lib/rpg-godot/builds"
	defaultDeployJournal = "/var/lib/rpg-godot/deploy-journal.jsonl"
	defaultAuthService   = "rpg-godot-auth.service"
	defaultGameService   = "rpg-godot-server.service"
	defaultDeployTimeout = "2m"
	defaultHealthTimeout = "30s"

	defaultBackupWorkDir   = "/var/lib/rpg-godot/backups"
	defaultBackupKeyFile   = "/etc/rpg-godot/backup.key"
	defaultBackupRetention = 30
	defaultBackupTimeout   = "15m"

	// DefaultAlertStateFile is the shared dedupe/recovery state. Auth and ops
	// point at the same file so a crash alert raised by systemd can be cleared
	// by the healthcheck timer.
	DefaultAlertStateFile = "/var/lib/rpg-godot/alerts.json"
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
	EnvReleaseDir         = "RPG_OPS_RELEASE_DIR"
	EnvDeploymentJournal  = "RPG_OPS_DEPLOY_JOURNAL"
	EnvBackupWorkDir      = "RPG_OPS_BACKUP_WORK_DIR"
	EnvBackupDestination  = "RPG_OPS_BACKUP_DESTINATION"
	EnvBackupLocalDir     = "RPG_OPS_BACKUP_LOCAL_DIR"
	EnvBackupKeyFile      = "RPG_OPS_BACKUP_KEY_FILE"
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

// S3 is an S3-compatible backup destination. Credentials are deliberately not
// part of this document: the backup command reads them from the environment.
type S3 struct {
	Endpoint  string `json:"endpoint"`
	Region    string `json:"region"`
	Bucket    string `json:"bucket"`
	Prefix    string `json:"prefix"`
	PathStyle bool   `json:"path_style"`
}

// Backup configures encrypted off-site snapshots, retention, and the failure
// alert hook. The encryption key itself is never part of this document; only
// the path to a key file (or the name of an environment variable) is.
type Backup struct {
	WorkDir         string   `json:"work_dir"`
	Destination     string   `json:"destination"`
	LocalDir        string   `json:"local_dir"`
	S3              S3       `json:"s3"`
	KeyFile         string   `json:"key_file"`
	RetentionDays   int      `json:"retention_days"`
	AlertWebhookURL string   `json:"alert_webhook_url"`
	AlertCommand    []string `json:"alert_command"`
	Timeout         string   `json:"timeout"`
}

// Deployment is the code-deploy target. It names the verified release
// directory, the installed binary paths, the snapshot/backup/journal
// locations, and the systemd units the supervisor stops and starts.
type Deployment struct {
	ReleaseDir      string `json:"release_dir"`
	ManifestPath    string `json:"manifest_path"`
	ServerArtifact  string `json:"server_artifact"`
	AuthArtifact    string `json:"auth_artifact"`
	ServerBinary    string `json:"server_binary"`
	AuthBinary      string `json:"auth_binary"`
	SnapshotDir     string `json:"snapshot_dir"`
	BackupDir       string `json:"backup_dir"`
	JournalPath     string `json:"journal_path"`
	AuthService     string `json:"auth_service"`
	GameService     string `json:"game_service"`
	DeployTimeout   string `json:"deploy_timeout"`
	AutosaveTimeout string `json:"autosave_timeout"`
	HealthTimeout   string `json:"health_timeout"`
	Backup          Backup `json:"backup"`
}

// Config is the resolved ops configuration.
type Config struct {
	SchemaVersion int                `json:"schema_version"`
	Status        Status             `json:"status"`
	Deployment    Deployment         `json:"deployment"`
	Services      map[string]Service `json:"services"`

	// baseDir is the directory containing the config file. Relative paths in
	// the document resolve against it so one file can be moved with its data.
	baseDir string
}

// Overrides lets command-line flags win over the config file and environment.
// Empty values fall through.
type Overrides struct {
	Status     Status
	Deployment Deployment
	Backup     Backup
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
		Deployment: Deployment{
			ServerBinary:    defaultServerBinary,
			AuthBinary:      defaultAuthBinary,
			SnapshotDir:     defaultSnapshotDir,
			BackupDir:       defaultBuildBackup,
			JournalPath:     defaultDeployJournal,
			AuthService:     defaultAuthService,
			GameService:     defaultGameService,
			DeployTimeout:   defaultDeployTimeout,
			AutosaveTimeout: defaultAutosaveStaleAfter.String(),
			HealthTimeout:   defaultHealthTimeout,
			Backup: Backup{
				WorkDir:       defaultBackupWorkDir,
				Destination:   "local",
				KeyFile:       defaultBackupKeyFile,
				RetentionDays: defaultBackupRetention,
				Timeout:       defaultBackupTimeout,
			},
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
	applyDeploymentOverrides(&cfg.Deployment, overrides.Deployment)
	applyBackupOverrides(&cfg.Deployment.Backup, overrides.Backup)
	cfg.applyBackupDefaults()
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
	applyEnv(&c.Deployment.ReleaseDir, EnvReleaseDir)
	applyEnv(&c.Deployment.JournalPath, EnvDeploymentJournal)
	applyEnv(&c.Deployment.Backup.WorkDir, EnvBackupWorkDir)
	applyEnv(&c.Deployment.Backup.Destination, EnvBackupDestination)
	applyEnv(&c.Deployment.Backup.LocalDir, EnvBackupLocalDir)
	applyEnv(&c.Deployment.Backup.KeyFile, EnvBackupKeyFile)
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

func applyDeploymentOverrides(deployment *Deployment, overrides Deployment) {
	setIfNotEmpty(&deployment.ReleaseDir, overrides.ReleaseDir)
	setIfNotEmpty(&deployment.ManifestPath, overrides.ManifestPath)
	setIfNotEmpty(&deployment.ServerArtifact, overrides.ServerArtifact)
	setIfNotEmpty(&deployment.AuthArtifact, overrides.AuthArtifact)
	setIfNotEmpty(&deployment.ServerBinary, overrides.ServerBinary)
	setIfNotEmpty(&deployment.AuthBinary, overrides.AuthBinary)
	setIfNotEmpty(&deployment.SnapshotDir, overrides.SnapshotDir)
	setIfNotEmpty(&deployment.BackupDir, overrides.BackupDir)
	setIfNotEmpty(&deployment.JournalPath, overrides.JournalPath)
	setIfNotEmpty(&deployment.AuthService, overrides.AuthService)
	setIfNotEmpty(&deployment.GameService, overrides.GameService)
	setIfNotEmpty(&deployment.DeployTimeout, overrides.DeployTimeout)
	setIfNotEmpty(&deployment.AutosaveTimeout, overrides.AutosaveTimeout)
	setIfNotEmpty(&deployment.HealthTimeout, overrides.HealthTimeout)
}

func applyBackupOverrides(backup *Backup, overrides Backup) {
	setIfNotEmpty(&backup.WorkDir, overrides.WorkDir)
	setIfNotEmpty(&backup.Destination, overrides.Destination)
	setIfNotEmpty(&backup.LocalDir, overrides.LocalDir)
	setIfNotEmpty(&backup.S3.Endpoint, overrides.S3.Endpoint)
	setIfNotEmpty(&backup.S3.Region, overrides.S3.Region)
	setIfNotEmpty(&backup.S3.Bucket, overrides.S3.Bucket)
	setIfNotEmpty(&backup.S3.Prefix, overrides.S3.Prefix)
	if overrides.S3.PathStyle {
		backup.S3.PathStyle = true
	}
	setIfNotEmpty(&backup.KeyFile, overrides.KeyFile)
	if overrides.RetentionDays > 0 {
		backup.RetentionDays = overrides.RetentionDays
	}
	setIfNotEmpty(&backup.AlertWebhookURL, overrides.AlertWebhookURL)
	if len(overrides.AlertCommand) > 0 {
		backup.AlertCommand = append([]string(nil), overrides.AlertCommand...)
	}
	setIfNotEmpty(&backup.Timeout, overrides.Timeout)
}

// applyBackupDefaults fills zero values left by an explicit but partial
// `"backup": {}` document. It never invents credentials.
func (c *Config) applyBackupDefaults() {
	backup := &c.Deployment.Backup
	if strings.TrimSpace(backup.WorkDir) == "" {
		backup.WorkDir = defaultBackupWorkDir
	}
	if strings.TrimSpace(backup.Destination) == "" {
		backup.Destination = "local"
	}
	if strings.TrimSpace(backup.KeyFile) == "" {
		backup.KeyFile = defaultBackupKeyFile
	}
	if backup.RetentionDays <= 0 {
		backup.RetentionDays = defaultBackupRetention
	}
	if strings.TrimSpace(backup.Timeout) == "" {
		backup.Timeout = defaultBackupTimeout
	}
}

// normalizePaths resolves relative file paths against the config directory.
// URLs and host:port addresses are left untouched.
func (c *Config) normalizePaths() {
	c.Status.DatabasePath = c.resolvePath(c.Status.DatabasePath)
	c.Status.DeployDataDir = c.resolvePath(c.Status.DeployDataDir)
	c.Deployment.ReleaseDir = c.resolvePath(c.Deployment.ReleaseDir)
	c.Deployment.ManifestPath = c.resolvePath(c.Deployment.ManifestPath)
	c.Deployment.ServerArtifact = c.resolvePath(c.Deployment.ServerArtifact)
	c.Deployment.AuthArtifact = c.resolvePath(c.Deployment.AuthArtifact)
	c.Deployment.ServerBinary = c.resolvePath(c.Deployment.ServerBinary)
	c.Deployment.AuthBinary = c.resolvePath(c.Deployment.AuthBinary)
	c.Deployment.SnapshotDir = c.resolvePath(c.Deployment.SnapshotDir)
	c.Deployment.BackupDir = c.resolvePath(c.Deployment.BackupDir)
	c.Deployment.JournalPath = c.resolvePath(c.Deployment.JournalPath)
	c.Deployment.Backup.WorkDir = c.resolvePath(c.Deployment.Backup.WorkDir)
	c.Deployment.Backup.LocalDir = c.resolvePath(c.Deployment.Backup.LocalDir)
	c.Deployment.Backup.KeyFile = c.resolvePath(c.Deployment.Backup.KeyFile)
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
		"deploy_timeout":       c.Deployment.DeployTimeout,
		"autosave_timeout":     c.Deployment.AutosaveTimeout,
		"health_timeout":       c.Deployment.HealthTimeout,
		"backup_timeout":       c.Deployment.Backup.Timeout,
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

// DeployBudget returns the overall code-deploy budget.
func (d Deployment) DeployBudget() time.Duration {
	return Duration(d.DeployTimeout, 2*time.Minute)
}

// AutosaveBudget returns how long a code deploy waits for a quiescent autosave.
func (d Deployment) AutosaveBudget() time.Duration {
	return Duration(d.AutosaveTimeout, defaultAutosaveStaleAfter)
}

// HealthBudget returns how long a code deploy waits for the new or restored
// build to become healthy.
func (d Deployment) HealthBudget() time.Duration {
	return Duration(d.HealthTimeout, 30*time.Second)
}

// BackupBudget returns the overall backup or restore-drill budget.
func (b Backup) BackupBudget() time.Duration {
	return Duration(b.Timeout, 15*time.Minute)
}

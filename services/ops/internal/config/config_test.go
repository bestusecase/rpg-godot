package config

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestLoadDefaults(t *testing.T) {
	t.Setenv(EnvConfig, "")
	t.Setenv(EnvAuthURL, "")
	t.Setenv(EnvGameAdmin, "")
	cfg, err := Load("", Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Status.AuthURL != "http://127.0.0.1:8081" {
		t.Fatalf("AuthURL = %q", cfg.Status.AuthURL)
	}
	if cfg.Status.GameAdmin != "127.0.0.1:9101" {
		t.Fatalf("GameAdmin = %q", cfg.Status.GameAdmin)
	}
	if cfg.Status.AuthProbeTimeout() != 3*time.Second {
		t.Fatalf("auth timeout = %s", cfg.Status.AuthProbeTimeout())
	}
	if len(cfg.Services) != 0 {
		t.Fatalf("services = %v", cfg.Services)
	}
}

func TestLoadConfigFileResolvesRelativePaths(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	document := `{
  "schema_version": 1,
  "status": {
    "auth_url": "http://127.0.0.1:9091",
    "game_admin": "127.0.0.1:9191",
    "database_path": "data/auth.db",
    "deploy_data_dir": "deploy",
    "deploy_binary": "bin/data-deploy",
    "worker_stale_after": "90s",
    "autosave_stale_after": "30s"
  },
  "services": {
    "auth": {
      "command": ["/bin/true"],
      "workdir": "run",
      "pid_file": "run/auth.pid",
      "log_file": "log/auth.log",
      "stop_timeout": "2s"
    }
  }
}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := Load(path, Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Status.DatabasePath != filepath.Join(dir, "data/auth.db") {
		t.Fatalf("DatabasePath = %q", cfg.Status.DatabasePath)
	}
	if cfg.Status.DeployDataDir != filepath.Join(dir, "deploy") {
		t.Fatalf("DeployDataDir = %q", cfg.Status.DeployDataDir)
	}
	if cfg.Services["auth"].PIDFile != filepath.Join(dir, "run/auth.pid") {
		t.Fatalf("PIDFile = %q", cfg.Services["auth"].PIDFile)
	}
	if cfg.Services["auth"].Workdir != filepath.Join(dir, "run") {
		t.Fatalf("Workdir = %q", cfg.Services["auth"].Workdir)
	}
	if cfg.Status.WorkerStaleBudget() != 90*time.Second {
		t.Fatalf("worker stale budget = %s", cfg.Status.WorkerStaleBudget())
	}
}

func TestDeploymentDefaultsAndRelativePaths(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	document := `{
  "schema_version": 1,
  "deployment": {
    "release_dir": "releases/v0.2.0",
    "journal_path": "state/deploy.jsonl",
    "deploy_timeout": "90s",
    "health_timeout": "10s"
  }
}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := Load(path, Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Deployment.ReleaseDir != filepath.Join(dir, "releases/v0.2.0") {
		t.Fatalf("release dir = %q", cfg.Deployment.ReleaseDir)
	}
	if cfg.Deployment.JournalPath != filepath.Join(dir, "state/deploy.jsonl") {
		t.Fatalf("journal = %q", cfg.Deployment.JournalPath)
	}
	if cfg.Deployment.ServerBinary != "/usr/local/bin/rpg-godot-server" {
		t.Fatalf("server binary default = %q", cfg.Deployment.ServerBinary)
	}
	if cfg.Deployment.DeployBudget() != 90*time.Second {
		t.Fatalf("deploy budget = %s", cfg.Deployment.DeployBudget())
	}
	if cfg.Deployment.HealthBudget() != 10*time.Second {
		t.Fatalf("health budget = %s", cfg.Deployment.HealthBudget())
	}
}

func TestOverridesBeatFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	document := `{"schema_version":1,"status":{"auth_url":"http://127.0.0.1:1"}}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := Load(path, Overrides{Status: Status{
		AuthURL: "http://127.0.0.1:2",
	}})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Status.AuthURL != "http://127.0.0.1:2" {
		t.Fatalf("AuthURL = %q", cfg.Status.AuthURL)
	}
}

func TestBackupConfigDefaultsAndRelativePaths(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	document := `{
  "schema_version": 1,
  "deployment": {
    "backup": {
      "work_dir": "backup-work",
      "local_dir": "offsite",
      "key_file": "secrets/backup.key",
      "destination": "local",
      "retention_days": 14,
      "timeout": "90s"
    }
  }
}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := Load(path, Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	backup := cfg.Deployment.Backup
	if backup.WorkDir != filepath.Join(dir, "backup-work") {
		t.Fatalf("work dir = %q", backup.WorkDir)
	}
	if backup.LocalDir != filepath.Join(dir, "offsite") {
		t.Fatalf("local dir = %q", backup.LocalDir)
	}
	if backup.KeyFile != filepath.Join(dir, "secrets/backup.key") {
		t.Fatalf("key file = %q", backup.KeyFile)
	}
	if backup.RetentionDays != 14 {
		t.Fatalf("retention = %d", backup.RetentionDays)
	}
	if backup.BackupBudget() != 90*time.Second {
		t.Fatalf("budget = %s", backup.BackupBudget())
	}
}

func TestBackupConfigPartialSectionKeepsDefaults(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	if err := os.WriteFile(path, []byte(`{"schema_version":1,"deployment":{"backup":{}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := Load(path, Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.Deployment.Backup.RetentionDays != 30 {
		t.Fatalf("retention = %d", cfg.Deployment.Backup.RetentionDays)
	}
	if cfg.Deployment.Backup.Destination != "local" {
		t.Fatalf("destination = %q", cfg.Deployment.Backup.Destination)
	}
}

func TestLoadRejectsInvalidService(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "ops.json")
	document := `{"schema_version":1,"services":{"auth":{"command":["/bin/true"]}}}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Load(path, Overrides{}); err == nil {
		t.Fatal("expected missing pid_file error")
	}
}

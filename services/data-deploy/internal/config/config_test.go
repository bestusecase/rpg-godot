package config

import (
	"strings"
	"testing"
	"time"
)

func clearEnvironment(t *testing.T) {
	t.Helper()
	for _, name := range []string{
		envRepoURL,
		envDataDir,
		envMainBranch,
		envStagePrefixes,
		envPollInterval,
		envGodotBinary,
		envValidateTimeout,
		envManifestPath,
	} {
		t.Setenv(name, "")
	}
}

func TestDefaults(t *testing.T) {
	clearEnvironment(t)

	cfg, err := Load(Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.DataDir != "data/data-deploy" {
		t.Errorf("DataDir = %q", cfg.DataDir)
	}
	if cfg.MainBranch != "main" {
		t.Errorf("MainBranch = %q", cfg.MainBranch)
	}
	if len(cfg.StagePrefixes) != 1 || cfg.StagePrefixes[0] != "feat/" {
		t.Errorf("StagePrefixes = %v", cfg.StagePrefixes)
	}
	if cfg.PollInterval != 30*time.Second {
		t.Errorf("PollInterval = %v", cfg.PollInterval)
	}
	if cfg.GodotBinary != "godot" {
		t.Errorf("GodotBinary = %q", cfg.GodotBinary)
	}
	if cfg.ValidateTimeout != 2*time.Minute {
		t.Errorf("ValidateTimeout = %v", cfg.ValidateTimeout)
	}
	if cfg.ManifestPath != "content/manifest.json" {
		t.Errorf("ManifestPath = %q", cfg.ManifestPath)
	}
}

func TestOverridesWinOverEnvironment(t *testing.T) {
	clearEnvironment(t)
	t.Setenv(envRepoURL, "https://example.com/env.git")
	t.Setenv(envPollInterval, "1m")
	t.Setenv(envStagePrefixes, "env/")

	cfg, err := Load(Overrides{
		RepoURL:       "https://example.com/flag.git",
		DataDir:       "/tmp/deploy",
		MainBranch:    "trunk",
		StagePrefixes: "feat/, fix/ ,  ",
		PollInterval:  "5s",
		GodotBinary:   "/opt/godot",
		ManifestPath:  "content/other.json",
	})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.RepoURL != "https://example.com/flag.git" {
		t.Errorf("RepoURL = %q", cfg.RepoURL)
	}
	if cfg.DataDir != "/tmp/deploy" || cfg.MainBranch != "trunk" {
		t.Errorf("DataDir/MainBranch = %q/%q", cfg.DataDir, cfg.MainBranch)
	}
	if strings.Join(cfg.StagePrefixes, ",") != "feat/,fix/" {
		t.Errorf("StagePrefixes = %v", cfg.StagePrefixes)
	}
	if cfg.PollInterval != 5*time.Second {
		t.Errorf("PollInterval = %v", cfg.PollInterval)
	}
	if cfg.GodotBinary != "/opt/godot" || cfg.ManifestPath != "content/other.json" {
		t.Errorf("GodotBinary/ManifestPath = %q/%q", cfg.GodotBinary, cfg.ManifestPath)
	}
	if err := cfg.RequireRepo(); err != nil {
		t.Errorf("RequireRepo: %v", err)
	}
}

func TestEnvironmentIsUsed(t *testing.T) {
	clearEnvironment(t)
	t.Setenv(envRepoURL, "https://example.com/env.git")
	t.Setenv(envDataDir, "/srv/deploy")
	t.Setenv(envPollInterval, "45s")
	t.Setenv(envValidateTimeout, "90s")
	t.Setenv(envMainBranch, "production")

	cfg, err := Load(Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.RepoURL != "https://example.com/env.git" || cfg.DataDir != "/srv/deploy" {
		t.Errorf("RepoURL/DataDir = %q/%q", cfg.RepoURL, cfg.DataDir)
	}
	if cfg.PollInterval != 45*time.Second || cfg.ValidateTimeout != 90*time.Second {
		t.Errorf("intervals = %v/%v", cfg.PollInterval, cfg.ValidateTimeout)
	}
	if cfg.MainBranch != "production" {
		t.Errorf("MainBranch = %q", cfg.MainBranch)
	}
}

func TestInvalidValuesAreRejected(t *testing.T) {
	clearEnvironment(t)

	for name, overrides := range map[string]Overrides{
		"bad interval":       {PollInterval: "soon"},
		"zero interval":      {PollInterval: "0s"},
		"negative interval":  {PollInterval: "-1s"},
		"bad timeout":        {ValidateTimeout: "later"},
		"absolute manifest":  {ManifestPath: "/etc/manifest.json"},
		"escaping manifest":  {ManifestPath: "../manifest.json"},
		"empty main branch":  {MainBranch: " "},
		"blank prefixes":     {StagePrefixes: " , "},
		"refs prefix":        {StagePrefixes: "refs/heads/feat/"},
		"empty godot binary": {GodotBinary: " "},
	} {
		overrides := overrides
		t.Run(name, func(t *testing.T) {
			if _, err := Load(overrides); err == nil {
				t.Fatalf("Load(%+v) succeeded, want an error", overrides)
			}
		})
	}
}

func TestRequireRepo(t *testing.T) {
	clearEnvironment(t)

	cfg, err := Load(Overrides{})
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if err := cfg.RequireRepo(); err == nil {
		t.Fatal("RequireRepo succeeded without a repository")
	}
}

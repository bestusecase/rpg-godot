package update

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/release"
)

func releaseDirs(t *testing.T, installDir string) int {
	t.Helper()
	entries, err := os.ReadDir(filepath.Join(installDir, updateDirName, "releases"))
	if err != nil {
		return 0
	}
	return len(entries)
}

func stateConfig(t *testing.T, f *fixture, installDir, executable string) Config {
	t.Helper()
	server, client := startReleaseServer(t, f.dir)
	config := testConfig(t, server, client, installDir, executable, &bytes.Buffer{})
	config.TrustedKeys = trustedKeys(f)
	config.WithClient = true
	return config
}

func TestOptionalLauncherUpdateIsStagedAndReportedForRestart(t *testing.T) {
	f := newFixture(t, func(m *release.Manifest) {
		m.Compatibility.MinLauncher = "0.1.0"
		m.Launcher.MinVersion = "0.1.0"
	})
	installDir, executable := installLayout(t, "old-launcher")
	config := stateConfig(t, f, installDir, executable)

	checked, err := Check(context.Background(), config)
	if err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	if !checked.LauncherNewer || checked.LauncherStaged || checked.LauncherRequired {
		t.Fatalf("check before staging = %+v", checked)
	}

	result, err := Update(context.Background(), config)
	if err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	if !result.LauncherNewer || !result.LauncherStaged || result.LauncherRequired {
		t.Fatalf("update result = %+v, want a staged optional launcher", result)
	}
	if !result.ClientCurrent || !result.ClientInstalled || !result.Installed {
		t.Fatalf("client was not reported installed: %+v", result)
	}
	if got := readFile(t, executable); got != string(f.launcherBytes) {
		t.Fatalf("staged launcher was not placed on disk: %q", got)
	}
}

func TestLauncherBelowReleaseMinimumIsARequiredUpdate(t *testing.T) {
	f := newFixture(t, nil) // min_launcher 0.2.0; the running launcher is 0.1.0
	installDir, executable := installLayout(t, "old-launcher")
	config := stateConfig(t, f, installDir, executable)

	checked, err := Check(context.Background(), config)
	if err != nil {
		t.Fatalf("Check() error = %v", err)
	}
	if !checked.LauncherNewer || !checked.LauncherRequired {
		t.Fatalf("check = %+v, want a required launcher update", checked)
	}
	result, err := Update(context.Background(), config)
	if err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	if !result.LauncherStaged || !result.LauncherRequired {
		t.Fatalf("update result = %+v", result)
	}
}

func TestStagedLauncherIsNotInstalledAgainBeforeRestart(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "old-launcher")
	config := stateConfig(t, f, installDir, executable)
	if _, err := Update(context.Background(), config); err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	dirs := releaseDirs(t, installDir)
	state, err := loadState(installDir)
	if err != nil {
		t.Fatal(err)
	}

	// The window re-checks when it reappears; the old process still runs 0.1.0.
	again, err := Update(context.Background(), config)
	if err != nil {
		t.Fatalf("second Update() error = %v", err)
	}
	if !again.LauncherStaged || again.Installed || !again.ClientCurrent {
		t.Fatalf("second update = %+v, want staged and untouched", again)
	}
	if got := releaseDirs(t, installDir); got != dirs {
		t.Fatalf("the staged launcher was installed again: %d release dirs, want %d", got, dirs)
	}
	after, err := loadState(installDir)
	if err != nil {
		t.Fatal(err)
	}
	if after.Previous == nil || state.Previous == nil || after.Previous.Directory != state.Previous.Directory {
		t.Fatalf("the retained previous build changed: %+v -> %+v", state.Previous, after.Previous)
	}
}

func TestMissingClientIsInstalledWhenTheLauncherIsCurrent(t *testing.T) {
	f := newFixture(t, nil)
	installDir, executable := installLayout(t, "current-launcher")
	config := stateConfig(t, f, installDir, executable)
	config.CurrentVersion = f.manifest.Launcher.Version

	result, err := Update(context.Background(), config)
	if err != nil {
		t.Fatalf("Update() error = %v", err)
	}
	if result.LauncherNewer || result.LauncherStaged || result.LauncherRequired {
		t.Fatalf("a current launcher was reported as updated: %+v", result)
	}
	if !result.Installed || !result.ClientCurrent || !result.ClientInstalled {
		t.Fatalf("client was not repaired: %+v", result)
	}
	if got := readFile(t, filepath.Join(installDir, f.clientName)); got != string(f.clientBytes) {
		t.Fatalf("installed client = %q", got)
	}
}

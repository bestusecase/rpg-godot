package presenter_test

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

// updateFake scripts the release feed, the installer, and the process around
// the launcher. calls records the order of side effects.
type updateFake struct {
	check       presenter.UpdateResult
	checkErr    error
	install     presenter.UpdateResult
	installErr  error
	installs    int
	restarts    int
	restartErr  error
	calls       []string
	resolve     presenter.UpdateResult
	resolveErr  error
	resolved    []presenter.CompatibilityRejection
	launchErr   error
	launchStart bool
	p           *presenter.Presenter
	atShow      presenter.Snapshot
}

func (f *updateFake) build() *presenter.Presenter {
	f.p = presenter.New(presenter.Ports{
		LauncherVersion: "0.1.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return "p@example.com", "token", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			f.calls = append(f.calls, "check")
			return f.check, f.checkErr
		},
		InstallUpdate: func(_ context.Context, report func(float64, string)) (presenter.UpdateResult, error) {
			f.installs++
			f.calls = append(f.calls, "install")
			report(0.5, "Verifying")
			return f.install, f.installErr
		},
		ResolveCompatibility: func(_ context.Context, rejection presenter.CompatibilityRejection, _ func(float64, string)) (presenter.UpdateResult, error) {
			f.calls = append(f.calls, "resolve")
			f.resolved = append(f.resolved, rejection)
			return f.resolve, f.resolveErr
		},
		Restart: func(context.Context) error {
			f.restarts++
			f.calls = append(f.calls, "restart")
			return f.restartErr
		},
		Launch: func(_ context.Context, _, _, _ string, onStarted func()) error {
			f.calls = append(f.calls, "launch")
			if f.launchStart {
				onStarted()
				f.calls = append(f.calls, "process-exits")
			}
			return f.launchErr
		},
		OnGameStarted: func() { f.calls = append(f.calls, "hide") },
		OnGameExited: func() {
			f.calls = append(f.calls, "show")
			f.atShow = f.p.Snapshot()
		},
	})
	return f.p
}

func TestMissingClientIsInstalledEvenWhenTheLauncherIsCurrent(t *testing.T) {
	f := &updateFake{
		check:   presenter.UpdateResult{},
		install: presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true},
	}
	p := f.build()
	p.Start(context.Background())
	if f.installs != 1 {
		t.Fatalf("installs = %d, want the missing client installed", f.installs)
	}
	if got := p.Snapshot(); !got.PlayEnabled || got.PrimaryLabel != "Ready" || got.RestartAvailable || got.QuitRequested {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestStaleClientIsRepairedEvenWhenTheLauncherIsCurrent(t *testing.T) {
	f := &updateFake{
		check:   presenter.UpdateResult{ClientInstalled: true, Endpoints: testEndpoints},
		install: presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true},
	}
	p := f.build()
	p.Start(context.Background())
	if f.installs != 1 || !p.Snapshot().PlayEnabled {
		t.Fatalf("installs = %d snapshot = %+v", f.installs, p.Snapshot())
	}
}

func TestNewerLauncherIsStagedBeforeAnyRestart(t *testing.T) {
	f := &updateFake{
		check:   presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, LauncherNewer: true},
		install: presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true, LauncherNewer: true, LauncherStaged: true, LauncherVersion: "0.2.0"},
	}
	p := f.build()
	p.Start(context.Background())
	if strings.Join(f.calls, ",") != "check,install" {
		t.Fatalf("calls = %v, want the launcher staged by an install before anything restarts", f.calls)
	}
	if f.restarts != 0 {
		t.Fatal("an optional update restarted the launcher on its own")
	}
}

func TestRequiredLauncherUpdateRestartsAutomatically(t *testing.T) {
	f := &updateFake{
		check:   presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, LauncherNewer: true, LauncherRequired: true},
		install: presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true, LauncherNewer: true, LauncherStaged: true, LauncherRequired: true, LauncherVersion: "0.2.0"},
	}
	p := f.build()
	p.Start(context.Background())
	if strings.Join(f.calls, ",") != "check,install,restart" {
		t.Fatalf("calls = %v", f.calls)
	}
	got := p.Snapshot()
	if !got.QuitRequested || got.PlayEnabled || got.PrimaryLabel != "Restarting" {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestOptionalLauncherUpdateOffersRestartAndKeepsPlayAvailable(t *testing.T) {
	f := &updateFake{
		check:   presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, LauncherNewer: true},
		install: presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true, LauncherNewer: true, LauncherStaged: true, LauncherVersion: "0.2.0"},
	}
	p := f.build()
	p.Start(context.Background())
	got := p.Snapshot()
	if !got.RestartAvailable || !got.PlayEnabled || got.QuitRequested || got.Restarting {
		t.Fatalf("snapshot = %+v", got)
	}
	if !strings.Contains(got.Stage, "0.2.0") || !strings.Contains(got.Stage, "Restart") {
		t.Fatalf("stage = %q", got.Stage)
	}

	if err := p.Restart(context.Background()); err != nil {
		t.Fatalf("Restart() error = %v", err)
	}
	if f.restarts != 1 || !p.Snapshot().QuitRequested || p.Snapshot().PlayEnabled {
		t.Fatalf("restarts = %d snapshot = %+v", f.restarts, p.Snapshot())
	}
}

func TestAlreadyStagedLauncherIsNotInstalledAgainAtStartup(t *testing.T) {
	for _, required := range []bool{false, true} {
		f := &updateFake{check: presenter.UpdateResult{
			ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints,
			LauncherNewer: true, LauncherStaged: true, LauncherRequired: required, LauncherVersion: "0.2.0",
		}}
		p := f.build()
		p.Start(context.Background())
		got := p.Snapshot()
		if f.installs != 0 {
			t.Fatalf("required=%v: a staged launcher was installed again", required)
		}
		if required && (f.restarts != 1 || !got.QuitRequested) {
			t.Fatalf("required=%v: restarts=%d snapshot=%+v", required, f.restarts, got)
		}
		if !required && (f.restarts != 0 || !got.RestartAvailable || !got.PlayEnabled) {
			t.Fatalf("required=%v: restarts=%d snapshot=%+v", required, f.restarts, got)
		}
	}
}

func TestRestartFailureIsInlineAndKeepsTheWindowOpen(t *testing.T) {
	f := &updateFake{
		check:      presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, LauncherNewer: true, LauncherStaged: true, LauncherRequired: true},
		restartErr: errors.New("exec: permission denied"),
	}
	p := f.build()
	p.Start(context.Background())
	got := p.Snapshot()
	if got.QuitRequested || !got.RestartAvailable || !strings.Contains(got.Error, "restart") {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestOptionalLauncherStagingFailureDoesNotBlockPlay(t *testing.T) {
	f := &updateFake{
		check:      presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, LauncherNewer: true},
		installErr: errors.New("disk full"),
	}
	p := f.build()
	p.Start(context.Background())
	got := p.Snapshot()
	if !got.PlayEnabled || got.Warning == "" || got.Error != "" {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestHideOnSuccessfulStartAndReappearAtReady(t *testing.T) {
	f := &updateFake{
		check:       presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
		launchStart: true,
	}
	p := f.build()
	p.Start(context.Background())
	if err := p.Play(context.Background()); err != nil {
		t.Fatalf("Play() error = %v", err)
	}
	want := "check,launch,hide,process-exits,show,check"
	if got := strings.Join(f.calls, ","); got != want {
		t.Fatalf("calls = %s, want %s", got, want)
	}
	if f.atShow.PrimaryLabel != "Ready" || !f.atShow.PlayEnabled || f.atShow.Playing {
		t.Fatalf("window reappeared at %+v, want Ready", f.atShow)
	}
}

func TestWindowStaysVisibleWhenTheGameNeverStarts(t *testing.T) {
	f := &updateFake{
		check:     presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
		launchErr: errors.New("local handoff failed"),
	}
	p := f.build()
	p.Start(context.Background())
	if err := p.Play(context.Background()); err == nil {
		t.Fatal("a failed launch reported success")
	}
	for _, call := range f.calls {
		if call == "hide" || call == "show" {
			t.Fatalf("calls = %v: the window was hidden for a game that never started", f.calls)
		}
	}
}

func TestCompatibilityRejectionTriggersTheUpdatePath(t *testing.T) {
	rejection := &presenter.CompatibilityRejection{RequiredProtocol: 2, RequiredContentSchema: 1}
	f := &updateFake{
		check:       presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
		launchStart: true,
		launchErr:   rejection,
		resolve:     presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true},
	}
	p := f.build()
	p.Start(context.Background())
	if err := p.Play(context.Background()); err != nil {
		t.Fatalf("Play() error = %v, want the update path instead of a dialog error", err)
	}
	if len(f.resolved) != 1 || f.resolved[0] != *rejection {
		t.Fatalf("resolved = %+v", f.resolved)
	}
	got := p.Snapshot()
	if !got.PlayEnabled || got.Error != "" || got.PrimaryLabel != "Ready" {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestCompatibilityUpdateThatNeedsARestartRestarts(t *testing.T) {
	f := &updateFake{
		check:       presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
		launchStart: true,
		launchErr:   &presenter.CompatibilityRejection{RequiredProtocol: 2},
		resolve:     presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true, LauncherNewer: true, LauncherStaged: true, LauncherRequired: true},
	}
	p := f.build()
	p.Start(context.Background())
	_ = p.Play(context.Background())
	if f.restarts != 1 || !p.Snapshot().QuitRequested {
		t.Fatalf("restarts = %d snapshot = %+v", f.restarts, p.Snapshot())
	}
}

func TestCompatibilityRejectionWithNoSignedReleaseSaysSo(t *testing.T) {
	f := &updateFake{
		check:       presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
		launchStart: true,
		launchErr:   &presenter.CompatibilityRejection{RequiredProtocol: 9},
		resolve:     presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
	}
	p := f.build()
	p.Start(context.Background())
	if err := p.Play(context.Background()); err != nil {
		t.Fatalf("Play() error = %v", err)
	}
	got := p.Snapshot()
	if !strings.Contains(got.Error, "server operator") || f.restarts != 0 {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestCompatibilityUpdateFailureIsReported(t *testing.T) {
	f := &updateFake{
		check:       presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints},
		launchStart: true,
		launchErr:   &presenter.CompatibilityRejection{RequiredProtocol: 2},
		resolveErr:  errors.New("release feed unreachable"),
	}
	p := f.build()
	p.Start(context.Background())
	_ = p.Play(context.Background())
	if got := p.Snapshot(); !strings.Contains(got.Error, "Update failed") {
		t.Fatalf("snapshot = %+v", got)
	}
}

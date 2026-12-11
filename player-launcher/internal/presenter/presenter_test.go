package presenter_test

import (
	"context"
	"errors"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

func TestSignedOutPlayIsDisabled(t *testing.T) {
	p := presenter.New(presenter.Ports{LauncherVersion: "0.2.0"})
	if got := p.Snapshot(); got.PlayEnabled || got.SignedIn || got.PrimaryLabel != "Sign in" {
		t.Fatalf("initial snapshot = %+v", got)
	}
	if err := p.Play(context.Background()); err == nil {
		t.Fatal("signed-out Play was allowed")
	}
}

func TestSavedSessionAutoSignsInAndSavedClientEnablesPlay(t *testing.T) {
	checked := false
	p := presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return "player@example.com", "session-secret", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			checked = true
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, ClientVersion: "0.2.0"}, nil
		},
	})
	p.Start(context.Background())
	snapshot := p.Snapshot()
	if !checked {
		t.Fatal("Start did not check the release feed")
	}
	if !snapshot.SignedIn || snapshot.AccountEmail != "player@example.com" {
		t.Fatalf("saved session was not restored: %+v", snapshot)
	}
	if !snapshot.PlayEnabled || snapshot.PrimaryLabel != "Ready" {
		t.Fatalf("ready snapshot = %+v", snapshot)
	}
}

func TestSignInStoresSessionAndNeverKeepsPassword(t *testing.T) {
	var savedEmail, savedToken string
	p := presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		Login: func(_ context.Context, email, password string) (string, error) {
			if email != "player@example.com" || password != "correct horse" {
				return "", errors.New("bad credentials")
			}
			return "session-secret", nil
		},
		SaveSession: func(email, token string) error {
			savedEmail, savedToken = email, token
			return nil
		},
	})
	if err := p.SignIn(context.Background(), "player@example.com", "correct horse"); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	if savedEmail != "player@example.com" || savedToken != "session-secret" {
		t.Fatalf("saved session = %q %q", savedEmail, savedToken)
	}
	snapshot := p.Snapshot()
	if !snapshot.SignedIn || snapshot.AccountEmail != "player@example.com" {
		t.Fatalf("signed-in snapshot = %+v", snapshot)
	}
	if snapshot.PlayEnabled {
		t.Fatal("Play was enabled before the client check finished")
	}
}

func TestUpdateProgressAndReadyTransition(t *testing.T) {
	progress := make(chan float64, 3)
	done := make(chan struct{})
	p := presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			return presenter.UpdateResult{ClientCurrent: false, ClientInstalled: true, Endpoints: testEndpoints}, nil
		},
		InstallUpdate: func(_ context.Context, report func(float64, string)) (presenter.UpdateResult, error) {
			report(0.25, "Downloading")
			progress <- 0.25
			report(0.75, "Verifying")
			progress <- 0.75
			report(1.0, "Ready")
			close(done)
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints, Installed: true}, nil
		},
	})
	p.Start(context.Background())
	<-done
	snapshot := p.Snapshot()
	if snapshot.Updating || snapshot.Checking {
		t.Fatalf("update did not settle: %+v", snapshot)
	}
	if snapshot.Progress != 1.0 || snapshot.Stage != "Ready" {
		t.Fatalf("progress = %v stage = %q", snapshot.Progress, snapshot.Stage)
	}
	if snapshot.PlayEnabled {
		t.Fatal("Play enabled while signed out")
	}
	close(progress)
}

func TestUpdateFailureWithInstalledClientKeepsPlay(t *testing.T) {
	p := presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return "p@example.com", "token", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			return presenter.UpdateResult{ClientInstalled: true, Endpoints: testEndpoints, ClientVersion: "0.2.0"}, errors.New("offline")
		},
	})
	p.Start(context.Background())
	snapshot := p.Snapshot()
	if !snapshot.PlayEnabled {
		t.Fatalf("verified installed client was blocked: %+v", snapshot)
	}
	if snapshot.Warning == "" {
		t.Fatal("update failure did not warn")
	}
	if snapshot.Error != "" {
		t.Fatalf("non-blocking warning became an error: %q", snapshot.Error)
	}
}

func TestUpdateFailureWithoutClientDisablesPlayAndRetryRecovers(t *testing.T) {
	attempts := 0
	p := presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return "p@example.com", "token", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			attempts++
			if attempts == 1 {
				return presenter.UpdateResult{}, errors.New("unreachable")
			}
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints}, nil
		},
	})
	p.Start(context.Background())
	if p.Snapshot().PlayEnabled {
		t.Fatal("Play enabled without an installed client")
	}
	if p.Snapshot().Error == "" {
		t.Fatal("missing client failure was not surfaced")
	}
	p.RetryUpdate(context.Background())
	if !p.Snapshot().PlayEnabled || p.Snapshot().PrimaryLabel != "Ready" {
		t.Fatalf("retry did not recover: %+v", p.Snapshot())
	}
}

func TestPlayGatesAndGameExitRechecks(t *testing.T) {
	checks := 0
	launched := false
	p := presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return "p@example.com", "token", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			checks++
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints}, nil
		},
		Launch: func(_ context.Context, token, endpoint, clientPath string, _ func()) error {
			launched = true
			if token != "token" || endpoint != testEndpoints.Game {
				return errors.New("bad launch arguments")
			}
			return nil
		},
	})
	p.Start(context.Background())
	if err := p.Play(context.Background()); err != nil {
		t.Fatalf("Play() error = %v", err)
	}
	if !launched {
		t.Fatal("Play did not launch the installed client")
	}
	if checks < 2 {
		t.Fatalf("game exit did not re-check the feed (checks=%d)", checks)
	}
	if p.Snapshot().Playing {
		t.Fatal("Playing state survived the child exit")
	}
}

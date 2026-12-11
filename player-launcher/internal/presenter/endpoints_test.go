package presenter_test

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

var testEndpoints = presenter.Endpoints{
	Portal: "https://portal.example.test",
	Game:   "wss://game.example.test",
}

func endpointPresenter(check func() (presenter.UpdateResult, error), launched *string) *presenter.Presenter {
	return presenter.New(presenter.Ports{
		LauncherVersion: "0.2.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return "p@example.com", "token", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) { return check() },
		Launch: func(_ context.Context, _, endpoint, _ string, _ func()) error {
			*launched = endpoint
			return nil
		},
	})
}

func TestPlayUsesTheEndpointFromTheFreshVerifiedCheck(t *testing.T) {
	var launched string
	p := endpointPresenter(func() (presenter.UpdateResult, error) {
		return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints}, nil
	}, &launched)
	p.Start(context.Background())
	got := p.Snapshot()
	if !got.PlayEnabled || !got.EndpointsReady || got.EndpointsCached || got.Warning != "" {
		t.Fatalf("snapshot = %+v", got)
	}
	if err := p.Play(context.Background()); err != nil {
		t.Fatalf("Play() error = %v", err)
	}
	if launched != testEndpoints.Game {
		t.Fatalf("launched against %q, want the signed %q", launched, testEndpoints.Game)
	}
}

func TestFailedCheckWithCachedClientAndEndpointsKeepsPlayWithAWarning(t *testing.T) {
	var launched string
	p := endpointPresenter(func() (presenter.UpdateResult, error) {
		return presenter.UpdateResult{ClientInstalled: true, Endpoints: testEndpoints, EndpointsCached: true},
			errors.New("release feed unreachable")
	}, &launched)
	p.Start(context.Background())
	got := p.Snapshot()
	if !got.PlayEnabled || !got.EndpointsReady || !got.EndpointsCached {
		t.Fatalf("snapshot = %+v", got)
	}
	if !strings.Contains(got.Warning, "last verified") || got.Error != "" {
		t.Fatalf("warning = %q error = %q", got.Warning, got.Error)
	}
	if err := p.Play(context.Background()); err != nil {
		t.Fatalf("Play() error = %v", err)
	}
	if launched != testEndpoints.Game {
		t.Fatalf("launched against %q, want the cached verified %q", launched, testEndpoints.Game)
	}
}

func TestFailedCheckWithNoVerifiedCacheDisablesPlayAndOffersRetry(t *testing.T) {
	attempts := 0
	var launched string
	p := endpointPresenter(func() (presenter.UpdateResult, error) {
		attempts++
		if attempts == 1 {
			return presenter.UpdateResult{}, errors.New("release feed unreachable")
		}
		return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints}, nil
	}, &launched)
	p.Start(context.Background())
	got := p.Snapshot()
	if got.PlayEnabled || got.EndpointsReady || !got.RetryAvailable {
		t.Fatalf("snapshot = %+v", got)
	}
	if !strings.Contains(got.Error, "Retry") {
		t.Fatalf("error = %q should offer Retry", got.Error)
	}
	if err := p.Play(context.Background()); err == nil {
		t.Fatal("Play started without a verified endpoint")
	}
	p.RetryUpdate(context.Background())
	if got := p.Snapshot(); !got.PlayEnabled || got.RetryAvailable || got.Error != "" {
		t.Fatalf("after retry: %+v", got)
	}
}

func TestInstalledClientWithoutAnyVerifiedEndpointStaysBlocked(t *testing.T) {
	var launched string
	p := endpointPresenter(func() (presenter.UpdateResult, error) {
		return presenter.UpdateResult{ClientInstalled: true}, errors.New("release feed unreachable")
	}, &launched)
	p.Start(context.Background())
	got := p.Snapshot()
	if got.PlayEnabled || !got.RetryAvailable || got.Warning != "" {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestPlayIsBlockedWhenASuccessfulCheckCarriesNoEndpoint(t *testing.T) {
	var launched string
	p := endpointPresenter(func() (presenter.UpdateResult, error) {
		return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true}, nil
	}, &launched)
	p.Start(context.Background())
	if got := p.Snapshot(); got.PlayEnabled || got.EndpointsReady {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestEndpointsAreKnownBeforeTheSavedSessionIsValidated(t *testing.T) {
	var order []string
	p := presenter.New(presenter.Ports{
		LoadSession: func() (string, string, presenter.SessionState) {
			return "p@example.com", "token", presenter.SessionSaved
		},
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			order = append(order, "check")
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true, Endpoints: testEndpoints}, nil
		},
		ValidateSession: func(context.Context, string) error {
			order = append(order, "validate")
			return nil
		},
	})
	p.Start(context.Background())
	if got := strings.Join(order, ","); got != "check,validate" {
		t.Fatalf("order = %s: the portal address must be verified before any account call", got)
	}
}

func TestAccountActionsExplainAMissingVerifiedAddress(t *testing.T) {
	p := presenter.New(presenter.Ports{
		Login: func(context.Context, string, string) (string, error) { return "", presenter.ErrNoEndpoints },
	})
	_ = p.SignIn(context.Background(), "player@example.com", "correct horse")
	got := p.Snapshot()
	if !strings.Contains(got.AccountError, "verified") || !strings.Contains(got.AccountError, "Retry") {
		t.Fatalf("account error = %q", got.AccountError)
	}
	if strings.Contains(got.AccountError, "reach the server") {
		t.Fatalf("a missing address was reported as a network failure: %q", got.AccountError)
	}
}

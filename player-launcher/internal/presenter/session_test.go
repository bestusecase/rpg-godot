package presenter_test

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

// lifecycleFake records every session and credential-store call. The credential
// port stores the password only in `remembered`, mirroring the OS store.
type lifecycleFake struct {
	state       presenter.SessionState
	savedEmail  string
	savedToken  string
	validateErr error
	validated   []string

	loginEmail, loginPass string
	loginErr              error
	loginCalls            int

	remembered           *[2]string
	loadCredErr          error
	saveCredErr          error
	credSaves            int
	credDeletes          int
	cleared              int
	loggedOut            []string
	logoutErr            error
	launchErr            error
	storedSession        string
	storedSessionAccount string
}

func (f *lifecycleFake) ports() presenter.Ports {
	return presenter.Ports{
		LauncherVersion: "0.2.0",
		LoadSession: func() (string, string, presenter.SessionState) {
			return f.savedEmail, f.savedToken, f.state
		},
		SaveSession: func(email, token string) error {
			f.storedSession, f.storedSessionAccount = token, email
			return nil
		},
		ClearSession: func() error { f.cleared++; return nil },
		ValidateSession: func(_ context.Context, token string) error {
			f.validated = append(f.validated, token)
			return f.validateErr
		},
		Login: func(_ context.Context, email, password string) (string, error) {
			f.loginCalls++
			f.loginEmail, f.loginPass = email, password
			if f.loginErr != nil {
				return "", f.loginErr
			}
			return "fresh-session", nil
		},
		Logout: func(_ context.Context, token string) error {
			f.loggedOut = append(f.loggedOut, token)
			return f.logoutErr
		},
		LoadCredential: func(context.Context) (string, string, error) {
			if f.loadCredErr != nil {
				return "", "", f.loadCredErr
			}
			if f.remembered == nil {
				return "", "", presenter.ErrNoCredential
			}
			return f.remembered[0], f.remembered[1], nil
		},
		SaveCredential: func(_ context.Context, email, password string) error {
			f.credSaves++
			if f.saveCredErr != nil {
				return f.saveCredErr
			}
			f.remembered = &[2]string{email, password}
			return nil
		},
		DeleteCredential: func(context.Context) error {
			f.credDeletes++
			f.remembered = nil
			return nil
		},
		Launch: func(context.Context, string, string, string, func()) error { return f.launchErr },
		CheckUpdate: func(context.Context) (presenter.UpdateResult, error) {
			return presenter.UpdateResult{ClientCurrent: true, ClientInstalled: true}, nil
		},
		GameEndpoint: "wss://game.example.test",
	}
}

func TestRememberPasswordIsOffByDefaultAndStoresNothing(t *testing.T) {
	fake := &lifecycleFake{}
	p := presenter.New(fake.ports())
	if p.Snapshot().RememberPassword {
		t.Fatal("remember password defaults to on")
	}
	if err := p.SignIn(context.Background(), "player@example.com", "correct horse"); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	if fake.credSaves != 0 || fake.remembered != nil {
		t.Fatalf("a password was stored without opt-in: saves=%d", fake.credSaves)
	}
	if fake.credDeletes == 0 {
		t.Fatal("leaving the box off did not revoke an older remembered password")
	}
	if p.Snapshot().PasswordRemembered {
		t.Fatal("snapshot claims a password is remembered")
	}
}

func TestRememberPasswordOptInStoresOnlyThroughTheCredentialPort(t *testing.T) {
	fake := &lifecycleFake{}
	p := presenter.New(fake.ports())
	p.SetRememberPassword(true)
	if !p.Snapshot().RememberPassword {
		t.Fatal("the choice was not recorded")
	}
	if err := p.SignIn(context.Background(), "player@example.com", "correct horse"); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	if fake.remembered == nil || *fake.remembered != [2]string{"player@example.com", "correct horse"} {
		t.Fatalf("remembered = %v", fake.remembered)
	}
	got := p.Snapshot()
	if !got.PasswordRemembered || got.Warning != "" {
		t.Fatalf("snapshot = %+v", got)
	}
	if strings.Contains(got.Warning+got.Notice+got.AccountError+got.Error, "correct horse") {
		t.Fatalf("snapshot leaks the password: %+v", got)
	}
}

func TestRememberPasswordStoreFailureStillSignsInWithWarning(t *testing.T) {
	fake := &lifecycleFake{saveCredErr: errors.New("secret service unavailable: correct horse")}
	p := presenter.New(fake.ports())
	p.SetRememberPassword(true)
	if err := p.SignIn(context.Background(), "player@example.com", "correct horse"); err != nil {
		t.Fatalf("SignIn() error = %v", err)
	}
	got := p.Snapshot()
	if !got.SignedIn || got.PasswordRemembered {
		t.Fatalf("snapshot = %+v", got)
	}
	if !strings.Contains(got.Warning, "could not be remembered") || strings.Contains(got.Warning, "correct horse") {
		t.Fatalf("warning = %q", got.Warning)
	}
}

func TestSavedSessionRestoresSignedInScreenAfterValidation(t *testing.T) {
	fake := &lifecycleFake{state: presenter.SessionSaved, savedEmail: "player@example.com", savedToken: "saved-token"}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if got.Screen != presenter.ScreenMain || got.AccountEmail != "player@example.com" || !got.PlayEnabled {
		t.Fatalf("snapshot = %+v", got)
	}
	if len(fake.validated) != 1 || fake.validated[0] != "saved-token" || fake.cleared != 0 {
		t.Fatalf("validated=%v cleared=%d", fake.validated, fake.cleared)
	}
}

func TestSavedSessionIsKeptWhenValidationCannotReachTheServer(t *testing.T) {
	fake := &lifecycleFake{
		state: presenter.SessionSaved, savedEmail: "player@example.com", savedToken: "saved-token",
		validateErr: errors.New("auth service request failed: connection refused"),
	}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	if got := p.Snapshot(); !got.SignedIn || fake.cleared != 0 {
		t.Fatalf("an offline moment dropped the session: %+v cleared=%d", got, fake.cleared)
	}
}

func TestExpiredSessionClearsToLoginWithAMessage(t *testing.T) {
	fake := &lifecycleFake{state: presenter.SessionExpired, savedEmail: "player@example.com"}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.Notice, "expired") {
		t.Fatalf("snapshot = %+v", got)
	}
	if fake.cleared != 1 || fake.loginCalls != 0 || len(fake.validated) != 0 {
		t.Fatalf("cleared=%d logins=%d validated=%v", fake.cleared, fake.loginCalls, fake.validated)
	}
}

func TestRejectedSessionClearsToLoginWithAMessage(t *testing.T) {
	fake := &lifecycleFake{
		state: presenter.SessionSaved, savedEmail: "player@example.com", savedToken: "dead-token",
		validateErr: &auth.APIError{StatusCode: 401, Status: "invalid_session"},
	}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.Notice, "rejected") {
		t.Fatalf("snapshot = %+v", got)
	}
	if fake.cleared != 1 || got.PlayEnabled {
		t.Fatalf("cleared=%d play=%v", fake.cleared, got.PlayEnabled)
	}
}

func TestExpiredSessionSignsInSilentlyWithTheRememberedPassword(t *testing.T) {
	fake := &lifecycleFake{
		state: presenter.SessionExpired, savedEmail: "player@example.com",
		remembered: &[2]string{"player@example.com", "correct horse"},
	}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if !got.SignedIn || got.Screen != presenter.ScreenMain || got.Notice != "" {
		t.Fatalf("snapshot = %+v", got)
	}
	if fake.loginEmail != "player@example.com" || fake.loginPass != "correct horse" {
		t.Fatalf("login used %q/%q", fake.loginEmail, fake.loginPass)
	}
	if fake.storedSession != "fresh-session" || !got.PasswordRemembered || !got.RememberPassword {
		t.Fatalf("session=%q snapshot=%+v", fake.storedSession, got)
	}
}

func TestRejectedRememberedPasswordIsDeletedAndLoginIsShown(t *testing.T) {
	fake := &lifecycleFake{
		state:      presenter.SessionExpired,
		remembered: &[2]string{"player@example.com", "old password"},
		loginErr:   &auth.APIError{StatusCode: 401, Status: "invalid_credentials"},
	}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || fake.remembered != nil {
		t.Fatalf("snapshot = %+v remembered=%v", got, fake.remembered)
	}
	if !strings.Contains(got.Notice, "removed") || got.PasswordRemembered || got.RememberPassword {
		t.Fatalf("notice = %q snapshot = %+v", got.Notice, got)
	}
	if got.PendingEmail != "player@example.com" {
		t.Fatalf("the sign-in form lost the address: %+v", got)
	}
}

func TestRememberedPasswordSurvivesAnOfflineMoment(t *testing.T) {
	fake := &lifecycleFake{
		state:      presenter.SessionExpired,
		remembered: &[2]string{"player@example.com", "correct horse"},
		loginErr:   errors.New("auth service request failed: timeout"),
	}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	got := p.Snapshot()
	if got.SignedIn || fake.remembered == nil || !strings.Contains(got.AccountError, "reach the server") ||
		!strings.Contains(got.Notice, "expired") {
		t.Fatalf("snapshot = %+v remembered=%v", got, fake.remembered)
	}
	if !got.PasswordRemembered || !got.RememberPassword {
		t.Fatalf("remembered state was lost: %+v", got)
	}
}

func TestLogoutRevokesSessionAndForgetsTheRememberedPassword(t *testing.T) {
	fake := &lifecycleFake{}
	p := presenter.New(fake.ports())
	p.SetRememberPassword(true)
	_ = p.SignIn(context.Background(), "player@example.com", "correct horse")
	if fake.remembered == nil {
		t.Fatal("setup did not remember the password")
	}
	p.Logout(context.Background())
	if len(fake.loggedOut) != 1 || fake.loggedOut[0] != "fresh-session" {
		t.Fatalf("logout calls = %v", fake.loggedOut)
	}
	got := p.Snapshot()
	if fake.remembered != nil || fake.cleared == 0 {
		t.Fatalf("remembered=%v cleared=%d", fake.remembered, fake.cleared)
	}
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || got.RememberPassword || got.PasswordRemembered {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestLogoutStillClearsEverythingWhenTheServerCannotBeReached(t *testing.T) {
	fake := &lifecycleFake{logoutErr: errors.New("offline")}
	p := presenter.New(fake.ports())
	p.SetRememberPassword(true)
	_ = p.SignIn(context.Background(), "player@example.com", "correct horse")
	p.Logout(context.Background())
	if fake.remembered != nil || fake.cleared == 0 || p.Snapshot().SignedIn {
		t.Fatalf("remembered=%v cleared=%d snapshot=%+v", fake.remembered, fake.cleared, p.Snapshot())
	}
}

func TestForgetPasswordDeletesOnlyTheCredential(t *testing.T) {
	fake := &lifecycleFake{}
	p := presenter.New(fake.ports())
	p.SetRememberPassword(true)
	_ = p.SignIn(context.Background(), "player@example.com", "correct horse")
	if err := p.ForgetPassword(context.Background()); err != nil {
		t.Fatalf("ForgetPassword() error = %v", err)
	}
	got := p.Snapshot()
	if fake.remembered != nil || got.PasswordRemembered || got.RememberPassword || !got.SignedIn {
		t.Fatalf("remembered=%v snapshot=%+v", fake.remembered, got)
	}
}

func TestServerRejectingTheSessionAtPlayClearsToLogin(t *testing.T) {
	fake := &lifecycleFake{
		state: presenter.SessionSaved, savedEmail: "player@example.com", savedToken: "saved-token",
		launchErr: &auth.APIError{StatusCode: 401, Status: "invalid_session"},
	}
	p := presenter.New(fake.ports())
	p.Start(context.Background())
	err := p.Play(context.Background())
	if !errors.Is(err, presenter.ErrSessionRejected) {
		t.Fatalf("Play() error = %v, want ErrSessionRejected", err)
	}
	got := p.Snapshot()
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.Notice, "rejected") || fake.cleared != 1 {
		t.Fatalf("snapshot = %+v cleared=%d", got, fake.cleared)
	}
	if got.Playing {
		t.Fatal("Playing survived a rejected launch")
	}
}

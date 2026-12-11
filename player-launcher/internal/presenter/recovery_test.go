package presenter_test

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

type recoveryFake struct {
	requested    []string
	requestErr   error
	completed    []string
	completeErr  error
	loginErr     error
	loginEmail   string
	loginPass    string
	savedEmail   string
	savedToken   string
	sessionClear int
}

func (f *recoveryFake) ports() presenter.Ports {
	return presenter.Ports{
		LauncherVersion: "0.2.0",
		RequestPasswordReset: func(_ context.Context, email string) error {
			f.requested = append(f.requested, email)
			return f.requestErr
		},
		CompletePasswordReset: func(_ context.Context, code, password string) error {
			f.completed = append(f.completed, code+"|"+password)
			return f.completeErr
		},
		Login: func(_ context.Context, email, password string) (string, error) {
			f.loginEmail, f.loginPass = email, password
			if f.loginErr != nil {
				return "", f.loginErr
			}
			return "fresh-session", nil
		},
		SaveSession: func(email, token string) error {
			f.savedEmail, f.savedToken = email, token
			return nil
		},
		ClearSession: func() error { f.sessionClear++; return nil },
	}
}

func TestForgotPasswordRequestsResetAndMovesToCodeEntry(t *testing.T) {
	fake := &recoveryFake{}
	p := presenter.New(fake.ports())
	p.ShowForgotPassword("")
	if got := p.Snapshot().Screen; got != presenter.ScreenForgot {
		t.Fatalf("screen = %q", got)
	}
	if err := p.RequestPasswordReset(context.Background(), " player@example.com "); err != nil {
		t.Fatalf("RequestPasswordReset() error = %v", err)
	}
	if len(fake.requested) != 1 || fake.requested[0] != "player@example.com" {
		t.Fatalf("requested = %q", fake.requested)
	}
	got := p.Snapshot()
	if got.Screen != presenter.ScreenReset || got.AccountError != "" {
		t.Fatalf("snapshot = %+v", got)
	}
	// The service answer is generic, so the notice must not claim the address exists.
	if !strings.Contains(got.Notice, "If that address") || !strings.Contains(got.Notice, "one hour") {
		t.Fatalf("notice = %q", got.Notice)
	}
}

func TestForgotPasswordFailuresAreInline(t *testing.T) {
	p := presenter.New((&recoveryFake{}).ports())
	if err := p.RequestPasswordReset(context.Background(), "not-an-email"); err == nil {
		t.Fatal("malformed address was accepted")
	}
	if got := p.Snapshot(); got.AccountErrorField != "email" {
		t.Fatalf("snapshot = %+v", got)
	}

	fake := &recoveryFake{requestErr: &auth.APIError{StatusCode: 429, Status: "rate_limited", RetryAfter: 2 * time.Minute}}
	p = presenter.New(fake.ports())
	_ = p.RequestPasswordReset(context.Background(), "player@example.com")
	if got := p.Snapshot(); !strings.Contains(got.AccountError, "2 minutes") || got.Screen == presenter.ScreenReset {
		t.Fatalf("rate-limit snapshot = %+v", got)
	}

	fake = &recoveryFake{requestErr: errors.New("auth service request failed: connection refused")}
	p = presenter.New(fake.ports())
	_ = p.RequestPasswordReset(context.Background(), "player@example.com")
	if got := p.Snapshot(); !strings.Contains(got.AccountError, "reach the server") {
		t.Fatalf("network snapshot = %+v", got)
	}
}

func TestResetWithCodeSignsInWithTheNewPasswordAndClearsStaleSession(t *testing.T) {
	fake := &recoveryFake{}
	p := presenter.New(fake.ports())
	_ = p.RequestPasswordReset(context.Background(), "player@example.com")
	if err := p.CompletePasswordReset(context.Background(), " 654321 ", "brand new pass", "brand new pass"); err != nil {
		t.Fatalf("CompletePasswordReset() error = %v", err)
	}
	if len(fake.completed) != 1 || fake.completed[0] != "654321|brand new pass" {
		t.Fatalf("completed = %q", fake.completed)
	}
	if fake.sessionClear == 0 {
		t.Fatal("the stale local session was not cleared after the server revoked it")
	}
	if fake.loginEmail != "player@example.com" || fake.loginPass != "brand new pass" {
		t.Fatalf("auto sign-in used %q / %q", fake.loginEmail, fake.loginPass)
	}
	got := p.Snapshot()
	if !got.SignedIn || got.Screen != presenter.ScreenMain || got.AccountEmail != "player@example.com" {
		t.Fatalf("snapshot = %+v", got)
	}
	if fake.savedToken != "fresh-session" {
		t.Fatalf("fresh session was not saved: %q", fake.savedToken)
	}
}

func TestResetWithoutKnownEmailReturnsToSignIn(t *testing.T) {
	fake := &recoveryFake{}
	p := presenter.New(fake.ports())
	p.ShowReset()
	if got := p.Snapshot().Screen; got != presenter.ScreenReset {
		t.Fatalf("screen = %q", got)
	}
	if err := p.CompletePasswordReset(context.Background(), "654321", "brand new pass", "brand new pass"); err != nil {
		t.Fatalf("CompletePasswordReset() error = %v", err)
	}
	got := p.Snapshot()
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.Notice, "Password updated") {
		t.Fatalf("snapshot = %+v", got)
	}
	if fake.loginEmail != "" {
		t.Fatal("sign-in was attempted without an address")
	}
}

func TestResetAutoSignInFailureFallsBackToSignInWithNotice(t *testing.T) {
	fake := &recoveryFake{loginErr: errors.New("auth service request failed: timeout")}
	p := presenter.New(fake.ports())
	_ = p.RequestPasswordReset(context.Background(), "player@example.com")
	if err := p.CompletePasswordReset(context.Background(), "654321", "brand new pass", "brand new pass"); err != nil {
		t.Fatalf("reset itself succeeded but returned %v", err)
	}
	got := p.Snapshot()
	if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.Notice, "Password updated") {
		t.Fatalf("snapshot = %+v", got)
	}
	if got.PendingEmail != "player@example.com" {
		t.Fatalf("address was not kept for the sign-in form: %+v", got)
	}
}

func TestResetFailuresAreInline(t *testing.T) {
	cases := []struct {
		name            string
		code, pass, cnf string
		err             error
		field, want     string
	}{
		{"empty code", "", "brand new pass", "brand new pass", nil, "code", "reset code"},
		{"weak password", "654321", "short", "short", nil, "password", "at least 8"},
		{"mismatch", "654321", "brand new pass", "brand new pas", nil, "confirm", "do not match"},
		{"invalid code", "000000", "brand new pass", "brand new pass", apiError(400, "rejected", "password reset code is invalid or expired"), "code", "invalid or has expired"},
		{"server weak password", "654321", "aaaaaaaa", "aaaaaaaa", apiError(400, "rejected", "password must be at least 8 characters"), "password", "password"},
		{"rate limited", "654321", "brand new pass", "brand new pass", &auth.APIError{StatusCode: 429, Status: "rate_limited", RetryAfter: 20 * time.Second}, "", "20 seconds"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fake := &recoveryFake{completeErr: tc.err}
			p := presenter.New(fake.ports())
			p.ShowReset()
			if err := p.CompletePasswordReset(context.Background(), tc.code, tc.pass, tc.cnf); err == nil {
				t.Fatal("reset succeeded")
			}
			got := p.Snapshot()
			if got.Screen != presenter.ScreenReset || got.AccountErrorField != tc.field || !strings.Contains(got.AccountError, tc.want) {
				t.Fatalf("snapshot = %+v, want %q on %q", got, tc.want, tc.field)
			}
			if got.SignedIn {
				t.Fatal("failed reset signed the player in")
			}
			if strings.Contains(got.AccountError, tc.pass) && tc.pass != "" {
				t.Fatalf("error leaks the password: %q", got.AccountError)
			}
		})
	}
}

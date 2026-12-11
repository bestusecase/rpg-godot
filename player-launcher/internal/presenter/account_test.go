package presenter_test

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/player-launcher/internal/auth"
	"github.com/bestusecase/rpg-godot/player-launcher/internal/presenter"
)

type accountFake struct {
	registerCalls   []string
	registerDelayed bool
	registerErr     error
	verifyCodes     []string
	verifyErr       error
	resendEmails    []string
	resendDelayed   bool
	resendErr       error
	loginErr        error
	loginCalls      int
}

func (f *accountFake) ports() presenter.Ports {
	return presenter.Ports{
		LauncherVersion: "0.2.0",
		Register: func(_ context.Context, email, password, joinCode string) (bool, error) {
			f.registerCalls = append(f.registerCalls, fmt.Sprintf("%s|%s|%s", email, password, joinCode))
			return f.registerDelayed, f.registerErr
		},
		VerifyEmail: func(_ context.Context, code string) error {
			f.verifyCodes = append(f.verifyCodes, code)
			return f.verifyErr
		},
		ResendVerification: func(_ context.Context, email string) (bool, error) {
			f.resendEmails = append(f.resendEmails, email)
			return f.resendDelayed, f.resendErr
		},
		Login: func(context.Context, string, string) (string, error) {
			f.loginCalls++
			if f.loginErr != nil {
				return "", f.loginErr
			}
			return "session-secret", nil
		},
	}
}

func apiError(status int, code, message string) error {
	return &auth.APIError{StatusCode: status, Status: code, Message: message}
}

func signUp(p *presenter.Presenter) {
	p.ShowSignUp()
	_ = p.SignUp(context.Background(), "new@example.com", "correct horse", "correct horse", "INVITE-1")
}

func TestSignUpCollectsAllFieldsAndMovesToVerification(t *testing.T) {
	fake := &accountFake{}
	p := presenter.New(fake.ports())
	if got := p.Snapshot().Screen; got != presenter.ScreenSignIn {
		t.Fatalf("initial screen = %q", got)
	}
	p.ShowSignUp()
	if got := p.Snapshot().Screen; got != presenter.ScreenSignUp {
		t.Fatalf("screen after ShowSignUp = %q", got)
	}
	if err := p.SignUp(context.Background(), "new@example.com", "correct horse", "correct horse", "INVITE-1"); err != nil {
		t.Fatalf("SignUp() error = %v", err)
	}
	if len(fake.registerCalls) != 1 || fake.registerCalls[0] != "new@example.com|correct horse|INVITE-1" {
		t.Fatalf("register calls = %v", fake.registerCalls)
	}
	got := p.Snapshot()
	if got.Screen != presenter.ScreenVerify || got.PendingEmail != "new@example.com" {
		t.Fatalf("snapshot after sign-up = %+v", got)
	}
	if got.AccountError != "" || !strings.Contains(got.Notice, "new@example.com") {
		t.Fatalf("sent notice = %q error = %q", got.Notice, got.AccountError)
	}
}

func TestSignUpInvalidInputIsInlineAndMakesNoCall(t *testing.T) {
	cases := []struct {
		name                               string
		email, password, confirm, joinCode string
		field                              string
	}{
		{"missing email", "", "correct horse", "correct horse", "INVITE-1", "email"},
		{"malformed email", "nobody", "correct horse", "correct horse", "INVITE-1", "email"},
		{"short password", "new@example.com", "short", "short", "INVITE-1", "password"},
		{"mismatched confirmation", "new@example.com", "correct horse", "correct hors", "INVITE-1", "confirm"},
		{"missing join code", "new@example.com", "correct horse", "correct horse", "  ", "join_code"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fake := &accountFake{}
			p := presenter.New(fake.ports())
			p.ShowSignUp()
			if err := p.SignUp(context.Background(), tc.email, tc.password, tc.confirm, tc.joinCode); err == nil {
				t.Fatal("invalid input was accepted")
			}
			got := p.Snapshot()
			if got.Screen != presenter.ScreenSignUp || got.AccountError == "" || got.AccountErrorField != tc.field {
				t.Fatalf("snapshot = %+v, want inline error on %q", got, tc.field)
			}
			if len(fake.registerCalls) != 0 {
				t.Fatalf("invalid input reached the service: %v", fake.registerCalls)
			}
		})
	}
}

func TestSignUpServiceRejectionsAreInlinePlainLanguage(t *testing.T) {
	cases := []struct {
		name  string
		err   error
		field string
		want  string
	}{
		{"join code", apiError(403, "rejected", "invalid join code"), "join_code", "invitation code"},
		{"email", apiError(400, "rejected", "invalid email address"), "email", "email address"},
		{"weak password", apiError(400, "rejected", "password must be at least 8 characters"), "password", "password"},
		{"rate limit", &auth.APIError{StatusCode: 429, Status: "rate_limited", Message: "too many attempts; try again later", RetryAfter: 90 * time.Second}, "", "2 minutes"},
		{"network", errors.New("auth service request failed: dial tcp: connection refused"), "", "reach the server"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fake := &accountFake{registerErr: tc.err}
			p := presenter.New(fake.ports())
			signUp(p)
			got := p.Snapshot()
			if got.Screen != presenter.ScreenSignUp {
				t.Fatalf("screen = %q, want to stay on sign-up", got.Screen)
			}
			if got.AccountErrorField != tc.field || !strings.Contains(got.AccountError, tc.want) {
				t.Fatalf("error = %q field = %q, want %q on %q", got.AccountError, got.AccountErrorField, tc.want, tc.field)
			}
			if strings.Contains(got.AccountError, "correct horse") || strings.Contains(got.AccountError, "dial tcp") {
				t.Fatalf("error leaks password or transport detail: %q", got.AccountError)
			}
		})
	}
}

func TestDelayedEmailTellsPlayerToResendInsteadOfRegisteringAgain(t *testing.T) {
	fake := &accountFake{registerDelayed: true}
	p := presenter.New(fake.ports())
	signUp(p)
	got := p.Snapshot()
	if got.Screen != presenter.ScreenVerify {
		t.Fatalf("screen = %q", got.Screen)
	}
	for _, want := range []string{"delayed", "Resend", "do not register again"} {
		if !strings.Contains(got.Notice, want) {
			t.Fatalf("delayed notice %q is missing %q", got.Notice, want)
		}
	}
}

func TestVerifyByCodeReturnsToSignInWithEmailPrefilled(t *testing.T) {
	fake := &accountFake{}
	p := presenter.New(fake.ports())
	signUp(p)
	if err := p.VerifyCode(context.Background(), "  123456 "); err != nil {
		t.Fatalf("VerifyCode() error = %v", err)
	}
	if len(fake.verifyCodes) != 1 || fake.verifyCodes[0] != "123456" {
		t.Fatalf("verify codes = %q", fake.verifyCodes)
	}
	got := p.Snapshot()
	if got.Screen != presenter.ScreenSignIn || got.PendingEmail != "new@example.com" {
		t.Fatalf("snapshot = %+v", got)
	}
	if !strings.Contains(got.Notice, "verified") || got.AccountError != "" {
		t.Fatalf("notice = %q error = %q", got.Notice, got.AccountError)
	}
}

func TestVerifyRejectsEmptyAndBadCodesInline(t *testing.T) {
	fake := &accountFake{verifyErr: apiError(400, "rejected", "verification code is invalid or expired")}
	p := presenter.New(fake.ports())
	signUp(p)
	if err := p.VerifyCode(context.Background(), ""); err == nil {
		t.Fatal("empty code was accepted")
	}
	if len(fake.verifyCodes) != 0 {
		t.Fatal("empty code reached the service")
	}
	if err := p.VerifyCode(context.Background(), "000000"); err == nil {
		t.Fatal("expired code was accepted")
	}
	got := p.Snapshot()
	if got.Screen != presenter.ScreenVerify || got.AccountErrorField != "code" || !strings.Contains(got.AccountError, "expired") {
		t.Fatalf("snapshot = %+v", got)
	}
}

func TestVerifyByLinkThenConfirmSignsIn(t *testing.T) {
	fake := &accountFake{loginErr: apiError(401, "invalid_credentials", "email or password is incorrect")}
	p := presenter.New(fake.ports())
	signUp(p)

	if err := p.ConfirmLinkVerified(context.Background(), "correct horse"); err == nil {
		t.Fatal("unverified account was signed in")
	}
	got := p.Snapshot()
	if got.Screen != presenter.ScreenVerify || got.SignedIn {
		t.Fatalf("snapshot = %+v", got)
	}
	if !strings.Contains(got.AccountError, "not verified yet") {
		t.Fatalf("unverified error = %q", got.AccountError)
	}

	fake.loginErr = nil
	if err := p.ConfirmLinkVerified(context.Background(), "correct horse"); err != nil {
		t.Fatalf("ConfirmLinkVerified() error = %v", err)
	}
	got = p.Snapshot()
	if !got.SignedIn || got.AccountEmail != "new@example.com" || got.Screen != presenter.ScreenMain {
		t.Fatalf("snapshot after confirmation = %+v", got)
	}
}

func TestResendReportsSentDelayedAndRateLimit(t *testing.T) {
	fake := &accountFake{}
	p := presenter.New(fake.ports())
	signUp(p)

	if err := p.ResendVerification(context.Background()); err != nil {
		t.Fatalf("ResendVerification() error = %v", err)
	}
	if len(fake.resendEmails) != 1 || fake.resendEmails[0] != "new@example.com" {
		t.Fatalf("resend emails = %v", fake.resendEmails)
	}
	if got := p.Snapshot(); !strings.Contains(got.Notice, "new@example.com") || got.AccountError != "" {
		t.Fatalf("sent snapshot = %+v", got)
	}

	fake.resendDelayed = true
	_ = p.ResendVerification(context.Background())
	if got := p.Snapshot(); !strings.Contains(got.Notice, "delayed") || !strings.Contains(got.Notice, "try Resend again") {
		t.Fatalf("delayed notice = %q", got.Notice)
	}

	fake.resendErr = &auth.APIError{StatusCode: 429, Status: "rate_limited", RetryAfter: 30 * time.Second}
	if err := p.ResendVerification(context.Background()); err == nil {
		t.Fatal("rate-limited resend succeeded")
	}
	if got := p.Snapshot(); !strings.Contains(got.AccountError, "30 seconds") || got.Notice != "" {
		t.Fatalf("rate-limit snapshot = %+v", got)
	}
}

func TestSignInFailuresAreInlinePlainLanguage(t *testing.T) {
	cases := []struct {
		name string
		err  error
		want string
	}{
		{"bad credentials", apiError(401, "invalid_credentials", "email or password is incorrect"), "incorrect"},
		{"already online", apiError(409, "already_online", "this account already has an active session"), "already signed in"},
		{"rate limited", &auth.APIError{StatusCode: 429, Status: "rate_limited", RetryAfter: 45 * time.Second}, "45 seconds"},
		{"network", errors.New("auth service request failed: i/o timeout"), "reach the server"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fake := &accountFake{loginErr: tc.err}
			p := presenter.New(fake.ports())
			if err := p.SignIn(context.Background(), "player@example.com", "secret pass"); err == nil {
				t.Fatal("sign-in succeeded")
			}
			got := p.Snapshot()
			if got.SignedIn || got.Screen != presenter.ScreenSignIn || !strings.Contains(got.AccountError, tc.want) {
				t.Fatalf("snapshot = %+v, want error containing %q", got, tc.want)
			}
			if strings.Contains(got.AccountError, "secret pass") {
				t.Fatalf("error leaks the password: %q", got.AccountError)
			}
		})
	}
}

func TestBadCredentialsHintAtUnverifiedAccountAndOfferVerification(t *testing.T) {
	fake := &accountFake{loginErr: apiError(401, "invalid_credentials", "email or password is incorrect")}
	p := presenter.New(fake.ports())
	_ = p.SignIn(context.Background(), "player@example.com", "wrong pass")
	if got := p.Snapshot(); !strings.Contains(got.AccountError, "verify") {
		t.Fatalf("error = %q does not mention verification", got.AccountError)
	}
	p.ShowVerify("player@example.com")
	got := p.Snapshot()
	if got.Screen != presenter.ScreenVerify || got.PendingEmail != "player@example.com" || got.AccountError != "" {
		t.Fatalf("snapshot = %+v", got)
	}
	p.ShowSignIn()
	if got := p.Snapshot(); got.Screen != presenter.ScreenSignIn || got.Notice != "" || got.AccountError != "" {
		t.Fatalf("snapshot after ShowSignIn = %+v", got)
	}
}

func TestMissingAccountPortsReportStableErrors(t *testing.T) {
	p := presenter.New(presenter.Ports{})
	p.ShowSignUp()
	if err := p.SignUp(context.Background(), "new@example.com", "correct horse", "correct horse", "INVITE-1"); err == nil {
		t.Fatal("unconfigured sign-up succeeded")
	}
	if p.Snapshot().AccountError == "" {
		t.Fatal("unconfigured sign-up showed no error")
	}
}

func TestShowVerifyWithoutAnAddressAsksForOneInline(t *testing.T) {
	p := presenter.New((&accountFake{}).ports())
	p.ShowVerify("  ")
	got := p.Snapshot()
	if got.Screen != presenter.ScreenSignIn || got.AccountErrorField != "email" || got.AccountError == "" {
		t.Fatalf("snapshot = %+v", got)
	}
}

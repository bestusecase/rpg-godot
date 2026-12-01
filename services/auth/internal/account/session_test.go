package account_test

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/password"
)

type countingHasher struct {
	inner account.PasswordHasher

	mu       sync.Mutex
	verifies int
}

func (h *countingHasher) Hash(plaintext string) (string, error) {
	return h.inner.Hash(plaintext)
}

func (h *countingHasher) Verify(encoded, plaintext string) (bool, error) {
	h.mu.Lock()
	h.verifies++
	h.mu.Unlock()
	return h.inner.Verify(encoded, plaintext)
}

func (h *countingHasher) VerifyCalls() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.verifies
}

func newCountingHasher(t *testing.T) *countingHasher {
	t.Helper()
	inner, err := password.NewWithIterations(1000)
	if err != nil {
		t.Fatalf("password.NewWithIterations() error = %v", err)
	}
	return &countingHasher{inner: inner}
}

func (f *fixture) registerVerified(t *testing.T, emailAddress string) {
	t.Helper()
	f.register(t, emailAddress, "correct horse battery staple", "203.0.113.10")
	messages := f.mail.Messages()
	if len(messages) == 0 {
		t.Fatal("registration sent no verification message")
	}
	if err := f.service.Verify(context.Background(), verificationCode(t, messages[len(messages)-1]), "203.0.113.10"); err != nil {
		t.Fatalf("Verify() error = %v", err)
	}
}

func TestUnknownEmailStillPerformsPasswordVerification(t *testing.T) {
	hasher := newCountingHasher(t)
	f := newFixture(t, func(options *account.Options) {
		options.Hasher = hasher
	})
	f.registerVerified(t, "player@example.com")

	baseline := hasher.VerifyCalls()
	_, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "missing@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.20",
	})
	if !errors.Is(err, account.ErrInvalidCredentials) {
		t.Fatalf("Login(unknown) error = %v, want ErrInvalidCredentials", err)
	}
	if got := hasher.VerifyCalls(); got != baseline+1 {
		t.Fatalf("unknown-email verify calls = %d, want %d", got, baseline+1)
	}

	_, err = f.service.Login(context.Background(), account.LoginRequest{
		Email:    "player@example.com",
		Password: "wrong password entirely",
		ClientIP: "203.0.113.21",
	})
	if !errors.Is(err, account.ErrInvalidCredentials) {
		t.Fatalf("Login(wrong password) error = %v, want ErrInvalidCredentials", err)
	}
	if got := hasher.VerifyCalls(); got != baseline+2 {
		t.Fatalf("wrong-password verify calls = %d, want %d", got, baseline+2)
	}
}

func TestLoginIssuesOneTwentyFourHourSessionAndRejectsUnverifiedAccounts(t *testing.T) {
	f := newFixture(t)
	f.register(t, "unverified@example.com", "correct horse battery staple", "203.0.113.10")

	_, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "unverified@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.30",
	})
	if !errors.Is(err, account.ErrInvalidCredentials) {
		t.Fatalf("Login(unverified) error = %v, want ErrInvalidCredentials", err)
	}
	var sessions int
	if err := f.db.QueryRow(`SELECT COUNT(*) FROM sessions`).Scan(&sessions); err != nil {
		t.Fatalf("count sessions: %v", err)
	}
	if sessions != 0 {
		t.Fatalf("unverified login created %d sessions", sessions)
	}

	f.registerVerified(t, "player@example.com")
	result, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    " Player@Example.com ",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.31",
	})
	if err != nil {
		t.Fatalf("Login() error = %v", err)
	}
	if result.Token == "" || result.Principal.Email != "player@example.com" || result.Principal.SessionID == 0 {
		t.Fatalf("login result = %+v", result)
	}
	if want := f.clock.Now().Add(account.SessionTTL); !result.ExpiresAt.Equal(want) {
		t.Fatalf("ExpiresAt = %s, want %s", result.ExpiresAt, want)
	}

	if _, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.32",
	}); !errors.Is(err, account.ErrSessionActive) {
		t.Fatalf("second Login() error = %v, want ErrSessionActive", err)
	}

	if err := f.service.Logout(context.Background(), result.Token); err != nil {
		t.Fatalf("Logout() error = %v", err)
	}
	if err := f.service.Logout(context.Background(), result.Token); err != nil {
		t.Fatalf("repeated Logout() error = %v", err)
	}
	if err := f.service.Logout(context.Background(), "unknown-token"); err != nil {
		t.Fatalf("Logout(unknown) error = %v", err)
	}
	if _, err := f.service.Authenticate(context.Background(), result.Token); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("Authenticate(after logout) error = %v, want ErrInvalidSession", err)
	}
}

func TestExpiredSessionDoesNotBlockLoginWhenTheFakeClockIsAheadOfWallTime(t *testing.T) {
	f := newFixture(t)
	f.clock.Set(time.Date(2030, time.January, 2, 3, 4, 5, 0, time.UTC))
	f.registerVerified(t, "future@example.com")

	first, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "future@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.50",
	})
	if err != nil {
		t.Fatalf("first Login() error = %v", err)
	}

	// The schema trigger uses SQLite's wall clock, which is behind this fake
	// clock. The service must still retire the aged-out row itself.
	f.clock.Advance(account.SessionTTL + time.Second)
	second, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "future@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.51",
	})
	if err != nil {
		t.Fatalf("second Login() after expiry error = %v", err)
	}
	if second.Token == first.Token {
		t.Fatal("reconnect reused the expired session token")
	}
	if _, err := f.service.Authenticate(context.Background(), first.Token); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("old Authenticate() error = %v, want ErrInvalidSession", err)
	}
}

func TestLogoutRevokesUnusedGameTokensButSessionExpiryDoesNot(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "logout-tokens@example.com")

	login, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "logout-tokens@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.60",
	})
	if err != nil {
		t.Fatalf("Login() error = %v", err)
	}

	first, err := f.service.IssueGameToken(context.Background(), login.Token)
	if err != nil {
		t.Fatalf("IssueGameToken(first) error = %v", err)
	}
	second, err := f.service.IssueGameToken(context.Background(), login.Token)
	if err != nil {
		t.Fatalf("IssueGameToken(second) error = %v", err)
	}

	if err := f.service.Logout(context.Background(), login.Token); err != nil {
		t.Fatalf("Logout() error = %v", err)
	}
	for name, gameToken := range map[string]string{"first": first.Token, "second": second.Token} {
		if _, err := f.service.ConsumeGameToken(context.Background(), gameToken); !errors.Is(err, account.ErrInvalidGameToken) {
			t.Fatalf("ConsumeGameToken(%s after logout) error = %v, want ErrInvalidGameToken", name, err)
		}
	}
	if _, err := f.service.IssueGameToken(context.Background(), login.Token); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("IssueGameToken(after logout) error = %v, want ErrInvalidSession", err)
	}

	// A fresh session can still issue a token. Advancing past session expiry
	// must not revoke it, because only explicit logout does that.
	reconnected, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "logout-tokens@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.61",
	})
	if err != nil {
		t.Fatalf("reconnect Login() error = %v", err)
	}
	f.clock.Advance(account.SessionTTL - 30*time.Second)
	expiring, err := f.service.IssueGameToken(context.Background(), reconnected.Token)
	if err != nil {
		t.Fatalf("IssueGameToken(before expiry) error = %v", err)
	}
	f.clock.Advance(40 * time.Second)

	principal, err := f.service.ConsumeGameToken(context.Background(), expiring.Token)
	if err != nil {
		t.Fatalf("ConsumeGameToken(after session expiry) error = %v", err)
	}
	if principal.Email != "logout-tokens@example.com" {
		t.Fatalf("consumed principal = %+v", principal)
	}
}

func TestGameHandoffTokenIsSingleUseAndSurvivesSessionExpiry(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	login, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.40",
	})
	if err != nil {
		t.Fatalf("Login() error = %v", err)
	}

	f.clock.Advance(account.SessionTTL - 30*time.Second)
	gameToken, err := f.service.IssueGameToken(context.Background(), login.Token)
	if err != nil {
		t.Fatalf("IssueGameToken() error = %v", err)
	}
	if want := f.clock.Now().Add(account.GameTokenTTL); !gameToken.ExpiresAt.Equal(want) {
		t.Fatalf("game token expiry = %s, want %s", gameToken.ExpiresAt, want)
	}

	f.clock.Advance(40 * time.Second)
	principal, err := f.service.ConsumeGameToken(context.Background(), gameToken.Token)
	if err != nil {
		t.Fatalf("ConsumeGameToken() after session expiry error = %v", err)
	}
	if principal.Email != "player@example.com" || principal.AccountID != login.Principal.AccountID || principal.SessionID != login.Principal.SessionID {
		t.Fatalf("consumed principal = %+v", principal)
	}
	if _, err := f.service.ConsumeGameToken(context.Background(), gameToken.Token); !errors.Is(err, account.ErrInvalidGameToken) {
		t.Fatalf("second ConsumeGameToken() error = %v, want ErrInvalidGameToken", err)
	}

	if _, err := f.service.Authenticate(context.Background(), login.Token); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("Authenticate(expired) error = %v, want ErrInvalidSession", err)
	}
	if _, err := f.service.IssueGameToken(context.Background(), login.Token); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("IssueGameToken(expired session) error = %v, want ErrInvalidSession", err)
	}
}

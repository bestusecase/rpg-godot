package account_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/bestusecase/rpg-godot/services/auth/internal/account"
	"github.com/bestusecase/rpg-godot/services/auth/internal/email"
)

func resetCode(t *testing.T, message email.Message) string {
	t.Helper()
	for _, line := range strings.Split(message.Text, "\n") {
		if code, ok := strings.CutPrefix(line, "Reset code: "); ok {
			return strings.TrimSpace(code)
		}
	}
	t.Fatalf("message has no reset code:\n%s", message.Text)
	return ""
}

func (f *fixture) requestReset(t *testing.T, address, clientIP string) account.ResetResult {
	t.Helper()
	result, err := f.service.RequestPasswordReset(context.Background(), account.ResetRequest{
		Email:    address,
		ClientIP: clientIP,
	})
	if err != nil {
		t.Fatalf("RequestPasswordReset(%q) error = %v", address, err)
	}
	return result
}

func (f *fixture) completeReset(t *testing.T, token, plaintext, clientIP string) error {
	t.Helper()
	return f.service.CompletePasswordReset(context.Background(), account.CompleteResetRequest{
		Token:    token,
		Password: plaintext,
		ClientIP: clientIP,
	})
}

func (f *fixture) verifiedAccountID(t *testing.T, address string) int64 {
	t.Helper()
	f.registerVerified(t, address)
	var accountID int64
	if err := f.db.QueryRow(`SELECT id FROM accounts WHERE email = ?`, address).Scan(&accountID); err != nil {
		t.Fatalf("read account id: %v", err)
	}
	return accountID
}

func TestRequestPasswordResetSendsHashedOneHourTokenWithoutDisclosingExistence(t *testing.T) {
	f := newFixture(t)
	accountID := f.verifiedAccountID(t, "player@example.com")

	known := f.requestReset(t, " Player@Example.com ", "203.0.113.10")
	unknown := f.requestReset(t, "unknown@example.com", "203.0.113.11")
	if known != unknown {
		t.Fatalf("reset results differ: known=%+v unknown=%+v", known, unknown)
	}

	messages := f.mail.Messages()
	if len(messages) != 2 {
		t.Fatalf("messages = %d, want registration plus one reset", len(messages))
	}
	resetMessage := messages[1]
	if resetMessage.To != "player@example.com" {
		t.Fatalf("reset recipient = %q", resetMessage.To)
	}
	code := resetCode(t, resetMessage)

	var (
		tokenHash, kind, expiresAt, createdAt string
		usedAt                                *string
	)
	err := f.db.QueryRow(`
		SELECT token_hash, kind, expires_at, created_at, used_at
		FROM email_tokens WHERE account_id = ? AND kind = 'reset_password'`,
		accountID,
	).Scan(&tokenHash, &kind, &expiresAt, &createdAt, &usedAt)
	if err != nil {
		t.Fatalf("read reset token: %v", err)
	}
	if kind != "reset_password" {
		t.Fatalf("token kind = %q, want reset_password", kind)
	}
	if usedAt != nil {
		t.Fatal("new reset token is already used")
	}
	if tokenHash == code {
		t.Fatal("raw reset token was stored")
	}
	sum := sha256.Sum256([]byte(code))
	if tokenHash != hex.EncodeToString(sum[:]) {
		t.Fatal("stored reset token is not the SHA-256 hash of the delivered token")
	}
	wantExpiry := baseTime.Add(account.ResetTokenTTL).Format("2006-01-02T15:04:05.000Z")
	if expiresAt != wantExpiry {
		t.Fatalf("expires_at = %q, want %q", expiresAt, wantExpiry)
	}
	if createdAt != baseTime.Format("2006-01-02T15:04:05.000Z") {
		t.Fatalf("created_at = %q, want fake clock time", createdAt)
	}
}

func TestRequestPasswordResetInvalidatesOlderTokens(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	f.requestReset(t, "player@example.com", "203.0.113.10")
	oldCode := resetCode(t, f.mail.Messages()[1])

	f.requestReset(t, "player@example.com", "203.0.113.10")
	newCode := resetCode(t, f.mail.Messages()[2])
	if oldCode == newCode {
		t.Fatal("reset request reused the previous token")
	}

	if err := f.completeReset(t, oldCode, "replacement password", "203.0.113.10"); !errors.Is(err, account.ErrInvalidResetToken) {
		t.Fatalf("CompletePasswordReset(old code) error = %v, want ErrInvalidResetToken", err)
	}
	if err := f.completeReset(t, newCode, "replacement password", "203.0.113.10"); err != nil {
		t.Fatalf("CompletePasswordReset(new code) error = %v", err)
	}
}

func TestCompletePasswordResetChangesPasswordRevokesSessionsAndIsSingleUse(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	login, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.10",
	})
	if err != nil {
		t.Fatalf("Login() error = %v", err)
	}

	f.requestReset(t, "player@example.com", "203.0.113.10")
	code := resetCode(t, f.mail.Messages()[1])

	if err := f.completeReset(t, code, "replacement password", "203.0.113.10"); err != nil {
		t.Fatalf("CompletePasswordReset() error = %v", err)
	}

	// The reset revokes the session that existed before the password change.
	if _, err := f.service.Authenticate(context.Background(), login.Token); !errors.Is(err, account.ErrInvalidSession) {
		t.Fatalf("Authenticate(old session) error = %v, want ErrInvalidSession", err)
	}

	// The old password no longer works and the new one does.
	if _, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "player@example.com",
		Password: "correct horse battery staple",
		ClientIP: "203.0.113.11",
	}); !errors.Is(err, account.ErrInvalidCredentials) {
		t.Fatalf("Login(old password) error = %v, want ErrInvalidCredentials", err)
	}
	if _, err := f.service.Login(context.Background(), account.LoginRequest{
		Email:    "player@example.com",
		Password: "replacement password",
		ClientIP: "203.0.113.12",
	}); err != nil {
		t.Fatalf("Login(new password) error = %v", err)
	}

	var usedAt *string
	if err := f.db.QueryRow(
		`SELECT used_at FROM email_tokens WHERE kind = 'reset_password'`,
	).Scan(&usedAt); err != nil {
		t.Fatalf("read reset token: %v", err)
	}
	if usedAt == nil {
		t.Fatal("reset token was not marked used")
	}

	if err := f.completeReset(t, code, "another replacement", "203.0.113.13"); !errors.Is(err, account.ErrInvalidResetToken) {
		t.Fatalf("second CompletePasswordReset() error = %v, want ErrInvalidResetToken", err)
	}
}

func TestCompletePasswordResetRejectsExpiredToken(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")
	f.requestReset(t, "player@example.com", "203.0.113.10")
	code := resetCode(t, f.mail.Messages()[1])

	f.clock.Advance(account.ResetTokenTTL + time.Second)

	if err := f.completeReset(t, code, "replacement password", "203.0.113.10"); !errors.Is(err, account.ErrInvalidResetToken) {
		t.Fatalf("CompletePasswordReset(expired) error = %v, want ErrInvalidResetToken", err)
	}

	var storedHash string
	if err := f.db.QueryRow(`SELECT password_hash FROM accounts`).Scan(&storedHash); err != nil {
		t.Fatalf("read password hash: %v", err)
	}
	if ok, _ := f.hasher.Verify(storedHash, "replacement password"); ok {
		t.Fatal("expired reset token changed the password")
	}
	if ok, _ := f.hasher.Verify(storedHash, "correct horse battery staple"); !ok {
		t.Fatal("expired reset token changed the original password")
	}
}

func TestPasswordResetIsRateLimitedPerIPAndAccount(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")

	request := func(t *testing.T, address, clientIP string) error {
		_, err := f.service.RequestPasswordReset(context.Background(), account.ResetRequest{
			Email:    address,
			ClientIP: clientIP,
		})
		return err
	}

	for i := 0; i < account.DefaultLimits().ResetRequestPerEmail; i++ {
		if err := request(t, "player@example.com", "203.0.113.10"); err != nil {
			t.Fatalf("reset request %d error = %v", i+1, err)
		}
	}
	if err := request(t, "player@example.com", "203.0.113.99"); !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-email reset request error = %v, want ErrRateLimited", err)
	}

	f.clock.Advance(account.DefaultLimits().ResetRequestWindow)

	for i := 0; i < account.DefaultLimits().ResetRequestPerIP; i++ {
		address := "other" + string(rune('a'+i)) + "@example.com"
		if err := request(t, address, "203.0.113.20"); err != nil {
			t.Fatalf("distinct reset request %d error = %v", i+1, err)
		}
	}
	if err := request(t, "another@example.com", "203.0.113.20"); !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-IP reset request error = %v, want ErrRateLimited", err)
	}
}

func TestCompletePasswordResetIsRateLimitedPerIPAndAccount(t *testing.T) {
	f := newFixture(t)
	f.registerVerified(t, "player@example.com")
	f.requestReset(t, "player@example.com", "203.0.113.10")
	code := resetCode(t, f.mail.Messages()[1])

	complete := func(t *testing.T, token, clientIP string) error {
		return f.service.CompletePasswordReset(context.Background(), account.CompleteResetRequest{
			Token:    token,
			Password: "replacement password",
			ClientIP: clientIP,
		})
	}

	// The per-account limit is reached even when the token is already gone, so
	// an attacker cannot use a used token to probe the account limit.
	for i := 0; i < account.DefaultLimits().ResetCompletePerAccount; i++ {
		err := complete(t, code, "203.0.113."+string(rune('a'+i)))
		if err != nil && !errors.Is(err, account.ErrInvalidResetToken) {
			t.Fatalf("completion %d error = %v", i+1, err)
		}
	}
	err := complete(t, code, "203.0.113.200")
	if !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-account completion error = %v, want ErrRateLimited", err)
	}

	f.clock.Advance(account.DefaultLimits().ResetCompleteWindow)

	for i := 0; i < account.DefaultLimits().ResetCompletePerIP; i++ {
		_ = complete(t, "junk-reset-token", "203.0.113.40")
	}
	err = complete(t, "junk-reset-token", "203.0.113.40")
	if !errors.Is(err, account.ErrRateLimited) {
		t.Fatalf("per-IP completion error = %v, want ErrRateLimited", err)
	}
}

func TestRequestPasswordResetRejectsInvalidEmail(t *testing.T) {
	f := newFixture(t)
	if _, err := f.service.RequestPasswordReset(context.Background(), account.ResetRequest{
		Email:    "invalid",
		ClientIP: "203.0.113.10",
	}); !errors.Is(err, account.ErrInvalidEmail) {
		t.Fatalf("RequestPasswordReset(invalid email) error = %v, want ErrInvalidEmail", err)
	}
}
